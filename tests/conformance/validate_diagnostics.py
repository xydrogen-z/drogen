# SPDX-License-Identifier: AGPL-3.0-or-later
"""Validate every CLI JSON diagnostic envelope against the schema in docs/DIAGNOSTICS.md.

The schema is never duplicated here: it is extracted from the fenced JSON block that
carries the draft 2020-12 "$schema" marker inside docs/DIAGNOSTICS.md, then applied to
the output of `check <file> --diag-format json` for every fixture in
tests/conformance/fixtures/.

When the jsonschema package is available its Draft202012Validator is used. Otherwise a
small structural fallback walks the very same extracted schema and checks required
keys, allowed members, the schema_version constant, the status enum, and every
diagnostic record's required fields and types.

Usage:
    python tests/conformance/validate_diagnostics.py [--cli PATH] [--schema-from PATH]
"""

import argparse
import json
import os
import subprocess
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
FIXTURE_DIR = os.path.join("tests", "conformance", "fixtures")
DOC_PATH = os.path.join("docs", "DIAGNOSTICS.md")
SCHEMA_MARKER = "https://json-schema.org/draft/2020-12/schema"
PREBUILT_CANDIDATES = ("build/drogen", "build/drogen.exe", "build/drogen.bat", "drogen")
TIMEUT_SECONDS = 600

_TYPE_CHECKS = {
    "object": lambda v: isinstance(v, dict),
    "array": lambda v: isinstance(v, list),
    "string": lambda v: isinstance(v, str),
    "integer": lambda v: isinstance(v, int) and not isinstance(v, bool),
    "number": lambda v: isinstance(v, (int, float)) and not isinstance(v, bool),
    "boolean": lambda v: isinstance(v, bool),
    "null": lambda v: v is None,
}


class SchemaExtractionError(Exception):
    pass


class CliError(Exception):
    pass


def extract_schema(doc_path):
    """Return the draft 2020-12 JSON Schema object embedded in docs/DIAGNOSTICS.md."""
    if not os.path.isfile(doc_path):
        raise SchemaExtractionError("schema document not found: %s" % doc_path)
    with open(doc_path, "r", encoding="utf-8") as handle:
        lines = handle.read().splitlines()
    blocks = []
    current = None
    for line in lines:
        stripped = line.strip()
        if current is None:
            if stripped.startswith("```json"):
                current = []
            continue
        if stripped.startswith("```"):
            blocks.append("\n".join(current))
            current = None
            continue
        current.append(line)
    matches = []
    for block in blocks:
        if SCHEMA_MARKER not in block:
            continue
        try:
            parsed = json.loads(block)
        except ValueError as exc:
            raise SchemaExtractionError("embedded schema block is not valid JSON: %s" % exc)
        if isinstance(parsed, dict) and parsed.get("$schema") == SCHEMA_MARKER:
            matches.append(parsed)
    if not matches:
        raise SchemaExtractionError(
            "no embedded draft 2020-12 JSON Schema block found in %s" % doc_path
        )
    if len(matches) > 1:
        raise SchemaExtractionError(
            "found %d draft 2020-12 JSON Schema blocks in %s, expected one"
            % (len(matches), doc_path)
        )
    return matches[0]


def resolve_ref(ref, root):
    if not ref.startswith("#"):
        raise SchemaExtractionError("unsupported $ref: %s" % ref)
    node = root
    for part in ref.lstrip("#").lstrip("/").split("/"):
        if not part:
            continue
        if not isinstance(node, dict) or part not in node:
            raise SchemaExtractionError("unresolvable $ref: %s" % ref)
        node = node[part]
    return node


def json_type_name(value):
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, int):
        return "integer"
    if isinstance(value, float):
        return "number"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "array"
    if isinstance(value, dict):
        return "object"
    return type(value).__name__


def structural_check(instance, schema, root, path, errors):
    """Walk the extracted schema and collect structural violations."""
    if "$ref" in schema:
        structural_check(instance, resolve_ref(schema["$ref"], root), root, path, errors)
    one_of = schema.get("oneOf")
    if one_of is not None:
        matched = 0
        for branch in one_of:
            branch_errors = []
            structural_check(instance, branch, root, path, branch_errors)
            if not branch_errors:
                matched += 1
        if matched != 1:
            errors.append("%s: matched %d oneOf branches, expected 1" % (path, matched))
    if "const" in schema and instance != schema["const"]:
        errors.append(
            "%s: expected const %s, got %s"
            % (path, json.dumps(schema["const"]), json.dumps(instance))
        )
    if "enum" in schema and instance not in schema["enum"]:
        errors.append(
            "%s: %s is not one of the allowed values %s"
            % (path, json.dumps(instance), json.dumps(schema["enum"]))
        )
    declared = schema.get("type")
    if declared is not None:
        allowed = declared if isinstance(declared, list) else [declared]
        if not any(_TYPE_CHECKS.get(name, lambda _v: True)(instance) for name in allowed):
            errors.append(
                "%s: expected type %s, got %s"
                % (path, "/".join(allowed), json_type_name(instance))
            )
            return
    if isinstance(instance, dict):
        properties = schema.get("properties", {})
        for key in schema.get("required", []):
            if key not in instance:
                errors.append("%s: missing required member %s" % (path, key))
        if schema.get("additionalProperties") is False:
            for key in instance:
                if key not in properties:
                    errors.append("%s: unexpected member %s" % (path, key))
        for key, value in instance.items():
            if key in properties:
                structural_check(value, properties[key], root, "%s.%s" % (path, key), errors)
    if isinstance(instance, list):
        item_schema = schema.get("items")
        if item_schema is not None:
            for index, value in enumerate(instance):
                structural_check(value, item_schema, root, "%s[%d]" % (path, index), errors)
    if isinstance(instance, str) and "minLength" in schema:
        if len(instance) < schema["minLength"]:
            errors.append(
                "%s: string shorter than minLength %d" % (path, schema["minLength"])
            )
    if isinstance(instance, (int, float)) and not isinstance(instance, bool):
        if "minimum" in schema and instance < schema["minimum"]:
            errors.append("%s: %s is below minimum %s" % (path, instance, schema["minimum"]))


def build_validator(schema):
    """Return (callable, mode_label). Uses jsonschema when installed."""
    try:
        from jsonschema import Draft202012Validator
    except ImportError:
        def fallback(instance):
            errors = []
            structural_check(instance, schema, schema, "$", errors)
            return errors

        return fallback, "structural fallback"

    validator = Draft202012Validator(schema)

    def check(instance):
        errors = []
        for error in sorted(validator.iter_errors(instance), key=lambda e: list(e.path)):
            location = "$" + "".join(
                "[%d]" % part if isinstance(part, int) else ".%s" % part for part in error.path
            )
            errors.append("%s: %s" % (location, error.message))
        return errors

    return check, "jsonschema Draft202012Validator"


def resolve_command(cli_option):
    """Return a list prefix for invoking the compiler CLI, or None for the sbcl path."""
    if cli_option:
        if os.path.isfile(cli_option):
            return [os.path.abspath(cli_option)]
        found = None
        for entry in os.environ.get("PATH", "").split(os.pathsep):
            candidate = os.path.join(entry, cli_option)
            if os.path.isfile(candidate):
                found = candidate
                break
        if found is None:
            raise CliError("cannot find the CLI binary: %s" % cli_option)
        return [found]
    for candidate in PREBUILT_CANDIDATES:
        path = os.path.join(REPO_ROOT, candidate)
        if os.path.isfile(path):
            return [path]
    return None


def sbcl_eval_forms(cli_args):
    """Return the sequential --eval forms used when no prebuilt binary exists.

    They stay separate so each form is read only after the previous one ran and the
    asdf and drogen packages already exist.
    """
    quoted = " ".join(
        '"%s"' % str(arg).replace("\\", "\\\\").replace('"', '\\"') for arg in cli_args
    )
    return [
        "(require :asdf)",
        '(push (truename ".") asdf:*central-registry*)',
        "(let ((*standard-output* (make-broadcast-stream)) "
        "(*error-output* (make-broadcast-stream)) "
        "(*trace-output* (make-broadcast-stream))) "
        '(asdf:load-system "drogen"))',
        "(let ((code (drogen:cli-run (list %s) "
        ":out *standard-output* :err *error-output*))) "
        "(finish-output *standard-output*) "
        "(finish-output *error-output*) "
        "(uiop:quit code))" % quoted,
    ]


def parse_json_payload(text):
    """Return the first JSON object in text, or None when nothing parses."""
    stripped = text.strip()
    if not stripped:
        return None
    try:
        return json.loads(stripped)
    except ValueError:
        pass
    decoder = json.JSONDecoder()
    for index, char in enumerate(text):
        if char != "{":
            continue
        try:
            value, _end = decoder.raw_decode(text[index:])
        except ValueError:
            continue
        return value
    return None


def run_check(command_prefix, fixture_relpath):
    arguments = ["check", fixture_relpath, "--diag-format", "json"]
    if command_prefix is None:
        command = ["sbcl", "--non-interactive"]
        for form in sbcl_eval_forms(arguments):
            command.extend(("--eval", form))
    else:
        command = list(command_prefix) + arguments
    try:
        completed = subprocess.run(
            command,
            cwd=REPO_ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=TIMEUT_SECONDS,
        )
    except FileNotFoundError:
        raise CliError("cannot execute: %s" % command[0])
    except subprocess.TimeoutExpired:
        raise CliError("timed out after %ds: %s" % (TIMEUT_SECONDS, fixture_relpath))
    return (
        completed.returncode,
        completed.stdout.decode("utf-8", "replace"),
        completed.stderr.decode("utf-8", "replace"),
    )


def fixture_paths():
    directory = os.path.join(REPO_ROOT, FIXTURE_DIR)
    if not os.path.isdir(directory):
        raise CliError("fixture directory not found: %s" % directory)
    names = sorted(os.listdir(directory))
    negatives = [n for n in names if n.startswith("neg-") and n.endswith(".drg")]
    positives = [n for n in names if n.startswith("pos-") and n.endswith(".drg")]
    return negatives, positives


def check_fixture(validate, fixture_relpath, expect_error):
    problems = []
    exit_code, stdout, stderr = run_check(COMMAND_PREFIX, fixture_relpath)
    expected_exit = 1 if expect_error else 0
    if exit_code != expected_exit:
        problems.append(
            "exit code %d, expected %d (stderr: %s)"
            % (exit_code, expected_exit, stderr.strip()[:200])
        )
    payload = parse_json_payload(stdout)
    stream_used = "stdout"
    if payload is None:
        payload = parse_json_payload(stderr)
        stream_used = "stderr"
    if payload is None:
        problems.append("no JSON diagnostic envelope found on stdout or stderr")
        return problems
    if not isinstance(payload, dict):
        problems.append("JSON envelope on %s is not an object" % stream_used)
        return problems
    expected_status = "error" if expect_error else "ok"
    if payload.get("status") != expected_status:
        problems.append(
            "status is %s, expected %s"
            % (json.dumps(payload.get("status")), json.dumps(expected_status))
        )
    diagnostics = payload.get("diagnostics")
    if expect_error:
        if not isinstance(diagnostics, list) or not diagnostics:
            problems.append("expected a non-empty diagnostics array for a failing fixture")
    elif diagnostics != []:
        problems.append(
            "expected an empty diagnostics array for a passing fixture, got %s"
            % json.dumps(diagnostics)[:200]
        )
    for message in validate(payload):
        problems.append("schema violation: %s" % message)
    return problems


COMMAND_PREFIX = None


def main(argv):
    global COMMAND_PREFIX
    parser = argparse.ArgumentParser(
        description="Validate CLI JSON diagnostics against the docs/DIAGNOSTICS.md schema."
    )
    parser.add_argument(
        "--cli",
        default=None,
        help="path to a drogen binary; defaults to a prebuilt image or sbcl",
    )
    parser.add_argument(
        "--schema-from",
        default=os.path.join(REPO_ROOT, DOC_PATH),
        help="markdown document holding the embedded draft 2020-12 schema block",
    )
    options = parser.parse_args(argv)

    try:
        schema = extract_schema(options.schema_from)
        validate, mode_label = build_validator(schema)
        COMMAND_PREFIX = resolve_command(options.cli)
        negatives, positives = fixture_paths()
    except (SchemaExtractionError, CliError) as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return 1

    if not negatives and not positives:
        print("ERROR: no neg-*.drg or pos-*.drg fixtures found", file=sys.stderr)
        return 1

    failures = []
    total = 0
    for names, expect_error in ((negatives, True), (positives, False)):
        for name in names:
            fixture_relpath = "/".join((FIXTURE_DIR.replace(os.sep, "/"), name))
            total += 1
            try:
                problems = check_fixture(validate, fixture_relpath, expect_error)
            except CliError as exc:
                print("ERROR: %s" % exc, file=sys.stderr)
                return 1
            if problems:
                failures.append((fixture_relpath, problems))
                print("FAIL %s" % fixture_relpath)
                for problem in problems:
                    print("    %s" % problem)
            else:
                print("ok   %s" % fixture_relpath)

    print("validator: %s" % mode_label)
    if failures:
        print(
            "Diagnostic schema checks failed: %d of %d fixtures"
            % (len(failures), total)
        )
        return 1
    print("Diagnostic schema checks passed: %d fixtures" % total)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
