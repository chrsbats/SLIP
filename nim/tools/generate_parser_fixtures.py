"""Generate parser and workload fixtures from the Python reference."""

import json
import hashlib
from pathlib import Path
from runpy import run_path

from koine import Parser
from koine.parser import PlaceholderParser
from safer_yaml import load

ROOT = Path(__file__).resolve().parents[2]
TEST_CASES = run_path(str(ROOT / "tests/test_parser.py"))["TEST_CASES"]
PATH_CASES = run_path(str(ROOT / "tests/test_parser_paths.py"))
WORKLOADS = run_path(str(ROOT / "benchmarks/python_overhead.py"))

FIXTURES = Path(__file__).resolve().parents[1] / "tests" / "fixtures"


def parser_for(path: Path, *, placeholder: bool = False):
    if placeholder:
        return PlaceholderParser(load(path))
    return Parser.from_file(str(path))


def ast_for(parser, source: str, start_rule: str | None = None):
    result = parser.parse(source, start_rule=start_rule)
    if result.get("status") != "success":
        raise RuntimeError(f"Python reference failed for {source!r}: {result}")
    return result["ast"]


def main() -> None:
    FIXTURES.mkdir(parents=True, exist_ok=True)
    cases = []

    main_parser = parser_for(ROOT / "grammar" / "slip_grammar.yaml")
    for name, source, _expected in TEST_CASES:
        cases.append(
            {
                "name": name,
                "grammar": "main",
                "placeholder": False,
                "start_rule": "",
                "source": source,
                "ast": ast_for(main_parser, source),
            }
        )

    path_parser = parser_for(
        ROOT / "grammar" / "slip_path.yaml", placeholder=True,
    )
    for rule, group in (
        ("get_path", PATH_CASES["GET_PATH_TEST_CASES"]),
        ("piped_path", PATH_CASES["PIPED_PATH_TEST_CASES"]),
        ("set_path", PATH_CASES["SET_PATH_TEST_CASES"]),
        ("del_path", PATH_CASES["DEL_PATH_TEST_CASES"]),
    ):
        for name, source, _expected in group:
            cases.append(
                {
                    "name": f"{rule}:{name}",
                    "grammar": "path",
                    "placeholder": True,
                    "start_rule": rule,
                    "source": source,
                    "ast": ast_for(path_parser, source, rule),
                }
            )

    sig_parser = parser_for(
        ROOT / "grammar" / "slip_sig.yaml", placeholder=True,
    )
    for index, source in enumerate(
        [
            "",
            "a, b, rest...",
            "x: 10, y: 'raw' -> int",
            "a: a + b * 2",
            "x: `int` |where x > 0",
        ]
    ):
        cases.append(
            {
                "name": f"sig:{index}",
                "grammar": "sig",
                "placeholder": True,
                "start_rule": "",
                "source": source,
                "ast": ast_for(sig_parser, source),
            }
        )

    (FIXTURES / "parser_cases.json").write_text(
        json.dumps({"cases": cases}, sort_keys=True, separators=(",", ":"))
        + "\n"
    )
    root_ast = ast_for(main_parser, (ROOT / "slip" / "root.slip").read_text())
    (FIXTURES / "root_ast.json").write_text(
        json.dumps(root_ast, separators=(",", ":")) + "\n"
    )
    (FIXTURES / "workloads.json").write_text(json.dumps({
        "source_sha256": hashlib.sha256(
            WORKLOADS["SOURCE_PATH"].read_bytes(),
        ).hexdigest(),
        "cases": [
            {"name": name, "arguments": args, "expected": expected}
            for name, (_function, args, expected)
            in WORKLOADS["make_cases"]().items()
        ],
    }, indent=2) + "\n")
    print(f"wrote {len(cases)} parser cases and root AST to {FIXTURES}")


if __name__ == "__main__":
    main()
