import json
import os
from pathlib import Path
import unittest
from review import review, FILES, STAMPS


class Tests(unittest.TestCase):
    def setUp(self):
        self.raw = Path(os.environ["EXAMPLE"]).read_bytes()
        self.doc = json.loads(self.raw)
        self.assertEqual(self.doc["schema"], 2002)
        self.doc["schema"] = 2
        self.ev = self.doc["events"]
        self.at = next(i for i, row in enumerate(self.ev) if row["kind"] == "attempt")
        self.lock = self.ev[self.at+1]
        self.post = self.ev[-1]

    def check(self, expected):
        self.assertTrue(review(json.dumps(self.doc).encode()).startswith(expected))

    def test_positive_contract_and_separate_test_schema(self):
        self.assertEqual(review(self.raw), "INVALID")
        self.check("VALID ")
        self.assertEqual([r["file"] for r in self.lock["files"]], FILES)

    def test_each_bracket(self):
        for e in (self.lock, self.post):
            for stamp in [e["start"], e["end"]] + [r[n] for r in e["files"] for n in STAMPS]:
                stamp["available"] = not stamp["available"]
                self.check("INVALID")
                stamp["available"] = not stamp["available"]

    def test_foreground_while_unavailable(self):
        self.lock["start"]["state"] = 0
        self.check("INVALID")

    def test_each_control_and_denial(self):
        for i, r in enumerate(self.lock["files"]):
            old = r["result"]
            r["result"] = dict(access="exact", code=0) if i < 2 else dict(access="openError", code=13)
            self.check("FAIL")
            r["result"] = old

    def test_open_failure_is_not_generic_denial(self):
        r = self.lock["files"][0]
        for access, code in (("openError", 2), ("openError", 5), ("readError", 13), ("closeError", 1)):
            r["result"] = dict(access=access, code=code)
            self.check("INCONCLUSIVE")
        r["result"] = dict(access="openError", code=1)
        self.check("VALID ")

    def test_lost_or_wrong_metadata(self):
        r = self.lock["files"][0]
        r["manager"] = "missing"
        self.check("INCONCLUSIVE")
        r["manager"] = "c"
        self.check("FAIL")

    def test_changed_post_unlock(self):
        self.post["files"][0]["result"]["access"] = "mismatch"
        self.check("FAIL")

    def test_all_aliases(self):
        for e in (self.post, self.lock):
            for r in e["files"]:
                old = r["alias"]
                r["alias"] = 60
                self.check("INVALID")
                r["alias"] = old

    def test_generation_swap_or_wrong_method(self):
        self.ev[4]["files"][0]["alias"] = self.ev[3]["files"][0]["alias"]
        self.check("FAIL")

    def test_wrong_fixture_and_duplicate(self):
        self.lock["files"][2] = self.lock["files"][3]
        self.check("INVALID")

    def test_truncated_batch(self):
        self.lock["files"].pop()
        self.check("INCOMPLETE")

    def test_no_post_unlock(self):
        self.ev.pop()
        self.check("INCOMPLETE")

    def test_killed_or_partial(self):
        del self.ev[self.at+1:]
        self.check("INCOMPLETE")

    def test_no_rearm_after_return(self):
        self.ev[20]["kind"] = "foreground"
        self.check("INVALID")

    def test_duplicate_attempt(self):
        self.ev.insert(self.at, self.ev[self.at])
        self.check("INVALID")

    def test_will_is_not_proof(self):
        del self.ev[self.at-1:self.at+2]
        self.ev[self.at-2]["kind"] = "expired"
        self.check("INCONCLUSIVE")

    def test_suspension_gap(self):
        del self.ev[20:self.at+2]
        self.ev[20]["kind"] = "returned"
        self.check("SUSPENSION POSSIBLE")

    def test_absent_window(self):
        del self.ev[17:]
        self.ev[16]["kind"] = "deniedBudget"
        self.check("INCONCLUSIVE")

    def test_clock_reversal(self):
        self.lock["end"]["elapsed"] = 0
        self.check("INVALID")

    def test_stall(self):
        self.lock["end"]["elapsed"] += 3000
        self.check("INVALID")

    def test_expired_but_awake_clock_paused(self):
        for e in self.ev[self.at:]:
            for s in [e["start"], e["end"]] + [r[k] for r in e["files"] for k in STAMPS]:
                s["elapsed"] += 40000
        self.check("INVALID expired")

    def test_extra_fields(self):
        self.lock["files"][0]["path"] = "unexpected"
        self.check("INVALID")

    def test_input_limits_and_duplicate_key(self):
        for value in [b"{}", b"null", b"\x00", b"[", b'{"schema":2,"schema":2}', b"a"*262145]:
            self.assertEqual(review(value), "INVALID")

    def test_strict_types(self):
        self.lock["files"][0]["beforeOpen"]["available"] = 0
        self.check("INVALID")

    def test_adversarial_non_enum_value(self):
        self.lock["files"][0]["result"]["access"] = "reader-supplied error or path"
        self.check("INVALID")


if __name__ == "__main__":
    unittest.main()
