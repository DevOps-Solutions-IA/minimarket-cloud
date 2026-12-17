import unittest
from scripts.route import route
class Routing(unittest.TestCase):
    def test_local(self): self.assertEqual(route("deterministic")["action"],"LOCAL_TOOLS_ONLY")
    def test_economy(self): self.assertEqual(route("routine")["model"],"gpt-6-luna")
    def test_feature(self): self.assertEqual(route("feature")["effort"],"medium")
    def test_architecture(self): self.assertEqual(route("architecture")["effort"],"medium")
    def test_critical(self): self.assertEqual(route("routine",["money"])["tier"],"critical")
    def test_risk_floor(self): self.assertEqual(route("feature",["migration"])["effort"],"high")
    def test_retry(self): self.assertEqual(route("routine",failures=2)["tier"],"complex")
    def test_stop(self): self.assertEqual(route("critical",failures=4)["action"],"STOP_AND_DIAGNOSE")
    def test_claude(self): self.assertEqual(route("feature",agent="claude")["model"],"sonnet")
    def test_gemini(self): self.assertEqual(route("critical",agent="gemini")["model"],"pro")
    def test_invalid(self): self.assertRaises(ValueError,route,"routine",["unknown"])
    def test_no_downgrade(self): self.assertEqual(route("critical",agent="claude")["model"],"opus")
if __name__=="__main__": unittest.main()
