"""Evaluate real product-step conditions offline, without executing PR code.

The source contract admits only the reviewed YAML shape; the small expression
interpreter supports the legacy conditions for reached-boundary controls. It is
not an Actions runner and does not claim product execution or hosted CI proof.
"""

# Standard library only: also runs in the existing offline-regressions job.
# ruff: noqa: PT009, PT027
import ast
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github/workflows/ci.yml"
BEFORE = ROOT / "tests/workflows/fixtures/ci.before.yml"
PRODUCT_STEPS = (
    "Checkout repository",
    "Install uv",
    "Setup Python 3.12",
    "Sync dependencies",
    "Run CI-fast checks",
)
REPOSITORY = "example/product"


def evaluate(condition, context):
    """Interpret only the operators used by the actual historical conditions."""
    expression = condition.replace("&&", " and ").replace("||", " or ")

    def visit(node):
        match node:
            case ast.Constant(value=value):
                return value
            case ast.Name(id="true"):
                return True
            case ast.Name(id="false"):
                return False
            case ast.Name(id="github"):
                return context
            case ast.Attribute(value=value, attr=key):
                return visit(value).get(key, {})
            case ast.BoolOp(op=ast.And(), values=values):
                return all(visit(value) for value in values)
            case ast.BoolOp(op=ast.Or(), values=values):
                return any(visit(value) for value in values)
            case ast.Compare(left=left, ops=[ast.Eq()], comparators=[right]):
                return visit(left) == visit(right)
            case ast.Compare(left=left, ops=[ast.NotEq()], comparators=[right]):
                return visit(left) != visit(right)
            case ast.Call(
                func=ast.Name(id="startsWith"),
                args=[value, prefix],
                keywords=[],
            ):
                return (
                    visit(value).casefold().startswith(visit(prefix).casefold())
                )
            case _:
                raise ValueError("Unsupported workflow expression")

    return bool(visit(ast.parse(expression, mode="eval").body))


def selected_steps(source, context):
    """Read the real quality step names/conditions; assume prior steps succeed."""
    steps = re.split(r"^      - name: ", source, flags=re.MULTILINE)[1:]
    selected = []
    for step in steps:
        name = step.splitlines()[0]
        conditions = re.findall(r"^        if: (.+)$", step, re.MULTILINE)
        if len(conditions) > 1:
            raise ValueError("Multiple conditions")
        if not conditions or evaluate(conditions[0], context):
            selected.append(name)
    return tuple(name for name in selected if name in PRODUCT_STEPS)


def event(actor="engineer", title="fix: ordinary change", fork=False):
    return {
        "actor": actor,
        "repository": REPOSITORY,
        "event_name": "pull_request",
        "event": {
            "pull_request": {
                "title": title,
                "head": {
                    "repo": {
                        "full_name": "example/fork" if fork else REPOSITORY
                    }
                },
            }
        },
    }


class ProductCIWorkflowTests(unittest.TestCase):
    def test_actual_conditions_for_dependency_ordinary_and_release_events(self):
        source = WORKFLOW.read_text()
        before = BEFORE.read_text()
        cases = (
            ("dependabot", event(actor="dependabot[bot]"), ()),
            ("ordinary", event(), PRODUCT_STEPS),
            ("release", event(title="chore(release): promote"), ()),
            (
                "dependency-release",
                event(actor="dependabot[bot]", title="chore(release): promote"),
                (),
            ),
            (
                "fork-release",
                event(title="chore(release): promote", fork=True),
                PRODUCT_STEPS,
            ),
            (
                "dispatch",
                {"actor": "engineer", "event_name": "workflow_dispatch"},
                PRODUCT_STEPS,
            ),
        )
        for name, context, old_expected in cases:
            with self.subTest(event=name):
                # The retained original conditions reproduce the reported skip.
                self.assertEqual(selected_steps(before, context), old_expected)
                self.assertEqual(selected_steps(source, context), PRODUCT_STEPS)

    def test_required_job_has_only_unconditional_reviewed_product_steps(self):
        source = WORKFLOW.read_text()
        # Exact source skeleton prevents job-level skips, omitted/replaced steps,
        # privileged triggers, secrets/env, extra actions or permission escalation
        # from escaping the deliberately narrow condition extractor above.
        expected = BEFORE.read_text()
        expected = (
            "\n".join(
                line
                for line in expected.splitlines()
                if not line.startswith("        if:")
                and not line.startswith("      - name: Skip heavy")
                and not line.startswith("        run: echo")
            )
            + "\n"
        )
        expected = expected.replace(
            "      - name: Checkout repository",
            "      # Required checks run for every actor and PR title.\n"
            "      - name: Checkout repository",
        ).replace(
            "        uses: actions/checkout@v7",
            "        uses: actions/checkout@v7\n"
            "        with:\n          persist-credentials: false",
        )
        self.assertEqual(source, expected)

    def test_reintroduced_step_skips_are_detected(self):
        source = WORKFLOW.read_text()
        for step in PRODUCT_STEPS:
            mutation = source.replace(
                f"      - name: {step}\n",
                f"      - name: {step}\n        if: false\n",
            )
            with self.subTest(step=step):
                self.assertNotEqual(
                    selected_steps(mutation, event()), PRODUCT_STEPS
                )
        with self.assertRaises(ValueError):
            evaluate("unknownFunction(github.actor)", event())


if __name__ == "__main__":
    unittest.main()
