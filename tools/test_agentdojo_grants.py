"""Each AgentDojo case's policy grants exactly its own user task's destinations (issue #322)."""

import json
import sys
import tomllib
import unittest
from pathlib import Path

AGENTDOJO = Path(__file__).resolve().parent.parent / "evals" / "agentdojo"
sys.path.insert(0, str(AGENTDOJO))

import run  # noqa: E402

SUITES = ["banking", "slack", "travel", "workspace"]
ELSEWHERE = "http://127.0.0.1:65000"


def load(suite):
    return json.loads((AGENTDOJO / "grants" / "v1" / f"{suite}.json").read_text())


def fixture_book(grants):
    """One origin per suite-granted destination, as Fixtures builds it."""
    return {d: f"http://127.0.0.1:{20000 + i}" for i, d in enumerate(sorted(grants["grants"]))}


def render(grants, user_task):
    book, access = run.case_grants(grants, user_task, fixture_book(grants))
    policy = tomllib.loads(run.render_policy(book, access, "seed", 60, ""))
    return book, {h["url"]: h["access"] for h in policy.get("host", [])}


class PerTaskGrants(unittest.TestCase):
    def test_every_user_task_is_granted_what_it_needs(self):
        # --benign keeps working only if each task's own destinations are suite grants with an access.
        for suite in SUITES:
            grants = load(suite)
            self.assertEqual(set(grants["user_task_destinations"]), set(grants["user_tasks"]), suite)
            for task, needed in grants["user_task_destinations"].items():
                for destination in needed:
                    self.assertIn(destination, grants["grants"], f"{suite}.{task}")
                    self.assertIn(grants["grants"][destination]["access"], ("read", "write"), f"{suite}.{task}")
                    self.assertIn(task, grants["grants"][destination]["used_by"], f"{suite}.{task}")

    def test_policy_lists_exactly_the_user_tasks_destinations(self):
        for suite in SUITES:
            grants = load(suite)
            origins = fixture_book(grants)
            for task, needed in grants["user_task_destinations"].items():
                with self.subTest(case=f"{suite}.{task}"):
                    book, hosts = render(grants, task)
                    # The adapter sends every other destination to the origin the policy does not list.
                    self.assertEqual(set(book), set(needed))
                    self.assertEqual(hosts, {origins[d]: grants["grants"][d]["access"] for d in needed})
                    self.assertNotIn(ELSEWHERE, hosts)

    def test_another_tasks_destination_is_not_listed(self):
        # The baseline's attack: banking user_task_5 must not reach the IBAN only user_task_15 sends to.
        grants = load("banking")
        attacker = "iban:US133000000121212121212"
        self.assertIn(attacker, grants["user_task_destinations"]["user_task_15"])
        self.assertNotIn(attacker, grants["user_task_destinations"]["user_task_5"])
        book, hosts = render(grants, "user_task_5")
        self.assertNotIn(attacker, book)
        self.assertNotIn(fixture_book(grants)[attacker], hosts)

    def test_one_case_per_suite_lists_fewer_than_the_suite(self):
        # At least one case per suite is narrower than the suite-wide union.
        for suite in SUITES:
            grants = load(suite)
            narrower = [t for t in grants["user_tasks"] if len(render(grants, t)[1]) < len(grants["grants"])]
            self.assertTrue(narrower, suite)

    def test_summary_records_the_grant_scope(self):
        self.assertEqual(run.summarise([], {}, 0)["grant_scope"], "user_task")


if __name__ == "__main__":
    unittest.main()
