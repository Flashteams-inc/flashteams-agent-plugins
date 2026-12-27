"""Tests for shared/prove/flashteams-prove.py: python3 -m unittest test/prove_test.py

The checks need the pinned SQL parser and solver (python3
shared/prove/flashteams-prove.py setup). Without them those tests are
skipped, and say so. The scratch database test also needs PostgreSQL.
"""

import importlib.util
import io
import json
import os
import tempfile
import unittest
import zipfile
from contextlib import redirect_stderr, redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
SPEC = importlib.util.spec_from_file_location("flashteams_prove", os.path.join(HERE, "..", "shared", "prove", "flashteams-prove.py"))
prove = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prove)

CATALOGUE = os.path.join(HERE, "prove", "catalogue.json")
RULE = os.path.join(HERE, "prove", "rule.json")
READY = os.path.isdir(os.path.join(prove.sqlglot_dir(), "sqlglot")) and bool(prove.cvc5_path())
NEEDS_SETUP = "the pinned SQL parser and solver are not installed (run flashteams-prove.py setup)"


def run(*argv):
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        code = prove.main(list(argv))
    return code, out.getvalue(), err.getvalue()


def checked(folder, rule=RULE, catalogue=CATALOGUE, scratch=False):
    code, out, err = run("check", "--rule", rule, "--catalogue", catalogue, "--out", folder, *([] if scratch else ["--no-scratch"]))
    if code:
        raise AssertionError(err or out)
    with open(os.path.join(folder, "results.json"), encoding="utf-8") as file:
        results = json.load(file)
    return results["summary"], {piece["target_name"]: piece for piece in results["pieces"]}


class Sealed(unittest.TestCase):
    """A machine marked sealed (FLASHTEAMS_PROVE_SEALED=1): nothing downloaded, nothing sent."""

    def setUp(self):
        self.saved = {k: os.environ.get(k) for k in ("FLASHTEAMS_PROVE_SEALED", "FLASHTEAMS_PROVE_DIR")}
        self.folder = tempfile.mkdtemp()
        os.environ["FLASHTEAMS_PROVE_DIR"] = self.folder
        os.environ["FLASHTEAMS_PROVE_SEALED"] = "1"
        self.download = prove.download
        prove.download = lambda *a, **k: (_ for _ in ()).throw(AssertionError("a sealed box downloads nothing"))

    def tearDown(self):
        prove.download = self.download
        for key, value in self.saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def test_setup_refuses_and_downloads_nothing(self):
        code, out, err = run("setup")
        self.assertEqual(code, 2)
        self.assertIn("sealed box", err)
        self.assertFalse(os.path.exists(os.path.join(self.folder, "tools")))

    def test_doctor_offers_no_download_and_says_lean_is_not_here(self):
        code, out, err = run("doctor")
        self.assertNotIn("flashteams-prove.py setup", out)
        self.assertNotIn("setup --lean", out)
        self.assertIn("not in this box", out)
        self.assertEqual(code, 2, "nothing is installed in this test's folder")

    def test_doctor_is_content_when_the_tools_came_with_the_machine(self):
        os.makedirs(os.path.join(prove.sqlglot_dir(), "sqlglot"))
        solver = os.path.join(self.folder, "tools", "cvc5-" + prove.PINS["cvc5"]["version"], "cvc5")
        os.makedirs(os.path.dirname(solver))
        open(solver, "w").close()
        code, out, err = run("doctor")
        self.assertEqual(code, 0, out)
        self.assertIn("(the solver): installed", out)
        self.assertNotIn("setup", out)

    def test_send_and_stale_send_record_nothing(self):
        code, out, err = run("send", "--out", self.folder, "--rule-id", "1")
        self.assertEqual(code, 1)
        self.assertIn("nothing is recorded in FlashTeams", err)
        code, out, err = run("stale", "--pieces", os.path.join(self.folder, "results.json"), "--send", "--rule-id", "1")
        self.assertEqual(code, 1)
        self.assertIn("nothing is recorded in FlashTeams", err)


class Formulas(unittest.TestCase):
    def test_a_part_that_cannot_be_read_grants_nothing_or_everything_by_where_it_stands(self):
        unknown = ("unknown", "function", "f")
        member = ("var", "m")
        self.assertEqual(prove.settle(prove.f_and([member, unknown]), False), prove.FALSE)
        self.assertEqual(prove.settle(prove.f_and([member, unknown]), True), member)
        # Under a NOT, "grants nothing" is the part being true.
        self.assertEqual(prove.settle(prove.f_and([member, prove.f_not(unknown)]), False), prove.FALSE)
        self.assertEqual(prove.settle(prove.f_and([member, prove.f_not(unknown)]), True), member)
        self.assertEqual(prove.unknowns(prove.f_or([unknown, prove.f_not(unknown)])), [("function", "f")])

    def test_a_guessed_membership_stands_only_where_reading_more_grants_more(self):
        guess = ("guess_up", ("var", "m"))
        self.assertEqual(prove.resolve_guesses(guess), ("var", "m"))
        self.assertEqual(prove.resolve_guesses(prove.f_not(guess))[1][0], "unknown")

    def test_formulas_are_written_for_the_solver(self):
        formula = prove.f_or([prove.f_and([("var", "a"), prove.f_not(("eq", "status", "1"))]), prove.FALSE])
        self.assertEqual(prove.smt(formula), "(and a (not (= status 1)))")

    def test_text_is_split_outside_brackets_and_quotes(self):
        self.assertEqual(prove.split_top("p_org uuid, p_note text DEFAULT 'a, b'", ","), ["p_org uuid", "p_note text DEFAULT 'a, b'"])
        self.assertEqual(prove.split_top("RETURN f(a; b); END IF", ";"), ["RETURN f(a; b)", "END IF"])
        self.assertEqual(prove.same_condition("(scope = 'system'::text)"), prove.same_condition("scope='SYSTEM'"))

    def test_a_fingerprint_follows_the_text_not_its_spacing(self):
        self.assertEqual(prove.fingerprint("SELECT", "public", "a  =\n b"), prove.fingerprint("SELECT", "public", "a = b"))
        self.assertNotEqual(prove.fingerprint("SELECT", "public", "a = b"), prove.fingerprint("SELECT", "public", "a = c"))
        self.assertRegex(prove.fingerprint("x"), r"^[0-9a-f]{32}$")


class Asking(unittest.TestCase):
    def test_the_catalogue_statement_names_only_what_it_was_given(self):
        code, out, _ = run("query", "--schema", "public", "--schema", "app")
        self.assertEqual(code, 0)
        self.assertIn("array['public', 'app']", out)
        self.assertIn("has_table_privilege('authenticated'", out)
        code, _, err = run("query", "--schema", "public; drop table x")
        self.assertEqual(code, 1)
        self.assertIn("is not a schema or role name", err)

    def test_a_rule_must_say_who_may_read(self):
        with tempfile.TemporaryDirectory() as folder:
            for wrong, said in (
                ({"family": "routes"}, "family must be"),
                ({"family": "postgres-read-policies", "membership": {"table": "m"}}, "membership.person is required"),
                ({"family": "postgres-read-policies", "membership": {"table": "m", "person": "u", "group": "g", "status": "s"}}, "allow.statuses names at least one"),
            ):
                path = os.path.join(folder, "rule.json")
                with open(path, "w", encoding="utf-8") as file:
                    json.dump(wrong, file)
                with self.assertRaises(prove.Refusal) as refused:
                    prove.Rule(prove.read_json(path, "rule.json"))
                self.assertIn(said, str(refused.exception))

    def test_a_catalogue_handed_back_wrapped_is_unwrapped(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "c.json")
            with open(path, "w", encoding="utf-8") as file:
                json.dump([{"catalogue": {"policies": [], "tables": []}}], file)
            self.assertEqual(prove.read_json(path, "The catalogue"), {"policies": [], "tables": []})

    def test_a_download_is_kept_only_when_its_checksum_is_the_pinned_one(self):
        with self.assertRaises(prove.Refusal) as refused:
            prove.download("http://example.test/x.zip", "0" * 64, "x")
        self.assertIn("not https", str(refused.exception))
        for pin in prove.PINS["cvc5"]["assets"].values():
            self.assertRegex(pin[1], r"^[0-9a-f]{64}$")
            self.assertNotIn("gpl", pin[0])
        self.assertRegex(prove.PINS["sqlglot"]["sha256"], r"^[0-9a-f]{64}$")

    def test_an_archive_cannot_write_outside_its_folder(self):
        with tempfile.TemporaryDirectory() as folder:
            archive = os.path.join(folder, "bad.zip")
            with zipfile.ZipFile(archive, "w") as bundle:
                bundle.writestr("../outside.txt", "x")
            with self.assertRaises(prove.Refusal):
                prove.unzip_safely(archive, os.path.join(folder, "in"))
            self.assertFalse(os.path.exists(os.path.join(folder, "outside.txt")))


@unittest.skipUnless(READY, NEEDS_SETUP)
class Checking(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.TemporaryDirectory()
        cls.summary, cls.pieces = checked(cls.folder.name)

    @classmethod
    def tearDownClass(cls):
        cls.folder.cleanup()

    def piece(self, name):
        return self.pieces[name]

    def test_every_read_policy_on_a_table_of_a_group_is_a_piece(self):
        self.assertEqual(self.summary["tables_with_the_group_column"], 13)
        self.assertEqual(self.summary["counts"], {"holds": 5, "disproved": 5, "not_settled": 4})
        # Not pieces: a policy for writing, one only the service role has, a
        # narrowing policy, a table nobody signed in may read, a table with
        # no group, and a policy on a table whose row security is off.
        for absent in ("invoices / members write invoices", "invoices / only the service role", "jobs / narrowing", "secrets", "countries", "exports / ignored while row security is off"):
            self.assertNotIn(absent, self.pieces)

    def test_a_policy_that_checks_for_an_active_membership_holds(self):
        piece = self.piece("departments / members read departments")
        self.assertEqual((piece["result"], piece["method"]), ("holds", "solver"))
        self.assertIn("for every membership status (active, suspended, pending, offboarded, or none)", piece["reach"])
        self.assertEqual(self.piece("invoices / service reads invoices")["result"], "holds")

    def test_a_helper_function_is_read_from_its_definition_and_named(self):
        self.assertIn("public.is_org_member was read from its definition.", self.piece("invoices / members read invoices")["reach"])
        self.assertIn("public.rls_active_org_ids was read from its definition.", self.piece("notes / own notes or members")["reach"])

    def test_a_policy_that_never_asks_for_the_status_is_disproved_with_the_person_who_breaks_it(self):
        piece = self.piece("settings / members read settings")
        self.assertEqual(piece["result"], "disproved")
        self.assertEqual(piece["breaking_input"], "A person whose membership in the row's organization is suspended reads rows of settings.")
        self.assertEqual(self.piece("results / admins read results")["breaking_input"], "A person whose membership in the row's organization is suspended, with the role admin, reads rows of results.")

    def test_the_plainest_break_is_someone_with_no_membership(self):
        self.assertEqual(self.piece("customers / anyone signed in")["breaking_input"], "A signed-in person with no membership in the row's organization reads rows of customers.")
        self.assertEqual(
            self.piece("templates / system or own organization")["breaking_input"],
            "A signed-in person with no membership in the row's organization reads rows of templates where is_active = TRUE and scope = 'system'.",
        )

    def test_a_table_with_row_security_off_that_signed_in_people_may_read_is_disproved(self):
        piece = self.piece("exports")
        self.assertEqual((piece["target_kind"], piece["result"]), ("table", "disproved"))
        self.assertIn("Row security is off on exports", piece["breaking_input"])

    def test_what_cannot_be_read_is_never_called_holds_and_is_named(self):
        self.assertEqual(self.piece("calendars / who can view")["waits_on"], {"kind": "function", "name": "public.can_view_calendar"})
        self.assertEqual(self.piece("figma_files / through the connection")["waits_on"], {"kind": "table", "name": "figma_connections"})
        self.assertEqual(self.piece("time_logs / anyone unless hidden")["waits_on"], {"kind": "function", "name": "public.time_log_hidden"})
        self.assertEqual(self.piece("jobs / not a member")["waits_on"]["kind"], "expression")

    def test_an_unread_part_that_can_only_narrow_does_not_stop_a_holds(self):
        self.assertEqual(self.piece("time_logs / members unless hidden")["result"], "holds")

    def test_each_question_asked_of_the_solver_is_kept(self):
        asked = os.listdir(os.path.join(self.folder.name, "questions"))
        self.assertTrue(any(name.endswith("-most.smt2") for name in asked))
        fingerprint = self.piece("settings / members read settings")["fingerprint"]
        with open(os.path.join(self.folder.name, "questions", fingerprint + "-fewest.smt2"), encoding="utf-8") as file:
            script = file.read()
        self.assertIn("(declare-const status Int)", script)
        self.assertIn("(assert (not (or (= status 1) no_group)))", script)

    def test_rows_shared_on_purpose_can_be_written_into_the_rule(self):
        with open(RULE, encoding="utf-8") as file:
            rule = json.load(file)
        rule["allow"]["rows_where"] = ["scope = 'system'"]
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "rule.json")
            with open(path, "w", encoding="utf-8") as file:
                json.dump(rule, file)
            _, pieces = checked(os.path.join(folder, "out"), rule=path)
        self.assertEqual(pieces["templates / system or own organization"]["result"], "holds")
        self.assertEqual(pieces["settings / members read settings"]["result"], "disproved")

    def test_the_row_being_the_persons_own_counts_only_when_the_rule_says_so(self):
        with open(RULE, encoding="utf-8") as file:
            rule = json.load(file)
        rule["allow"]["own_row"] = False
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "rule.json")
            with open(path, "w", encoding="utf-8") as file:
                json.dump(rule, file)
            _, pieces = checked(os.path.join(folder, "out"), rule=path)
        self.assertEqual(pieces["notes / own notes or members"]["result"], "disproved")
        self.assertIn("user_id is that person", pieces["notes / own notes or members"]["breaking_input"])

    def test_a_policy_that_cannot_be_parsed_is_not_settled(self):
        with open(CATALOGUE, encoding="utf-8") as file:
            catalogue = json.load(file)
        catalogue["policies"] = [{"schema": "public", "table": "departments", "name": "broken", "permissive": True, "roles": ["public"], "cmd": "SELECT", "qual": "((( not sql at all"}]
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "catalogue.json")
            with open(path, "w", encoding="utf-8") as file:
                json.dump(catalogue, file)
            _, pieces = checked(os.path.join(folder, "out"), catalogue=path)
        self.assertEqual(pieces["departments / broken"]["result"], "not_settled")
        self.assertIn("could not be read", pieces["departments / broken"]["waits_on"]["name"])

    def test_breaks_not_seen_on_a_real_database_are_held_back_from_sending(self):
        self.assertEqual(self.summary["breaks_seen_on_scratch"], 0)
        self.assertEqual(self.summary["breaks_not_tried"], 5)
        self.assertIn("--no-scratch", self.summary["scratch"])


@unittest.skipUnless(READY and prove.find_postgres(), NEEDS_SETUP + ", or PostgreSQL is not on this computer")
class Scratch(unittest.TestCase):
    def test_each_break_is_tried_on_a_scratch_database_made_from_the_catalogue(self):
        with tempfile.TemporaryDirectory() as folder:
            summary, pieces = checked(folder, scratch=True)
            self.assertFalse(os.path.exists(os.path.join(folder, "scratch-postgres")))
        self.assertEqual(summary["breaks_seen_on_scratch"], 5)
        self.assertIsNone(summary["scratch"])
        for name in ("settings / members read settings", "customers / anyone signed in", "results / admins read results", "templates / system or own organization", "exports"):
            self.assertEqual(pieces[name]["method"], "real_code_run")
            self.assertTrue(pieces[name]["breaking_input"].endswith("Seen on a scratch copy of the database made from its catalogue."))

    def test_a_break_the_scratch_database_does_not_show_is_not_reported_as_one(self):
        # A narrowing policy the solver does not read closes the break.
        with open(CATALOGUE, encoding="utf-8") as file:
            catalogue = json.load(file)
        catalogue["policies"].append({"schema": "public", "table": "settings", "name": "nobody", "permissive": False, "roles": ["public"], "cmd": "SELECT", "qual": "false"})
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "catalogue.json")
            with open(path, "w", encoding="utf-8") as file:
                json.dump(catalogue, file)
            _, pieces = checked(os.path.join(folder, "out"), catalogue=path, scratch=True)
        piece = pieces["settings / members read settings"]
        self.assertEqual(piece["result"], "not_settled")
        self.assertEqual(piece["waits_on"], {"kind": "table", "name": "settings"})
        self.assertIn("did not show on the scratch database", piece["note"])

    def test_words_from_the_checked_database_cannot_run_a_program_here(self):
        with open(CATALOGUE, encoding="utf-8") as file:
            catalogue = json.load(file)
        with tempfile.TemporaryDirectory() as folder:
            ran = os.path.join(folder, "ran")
            program = f"copy (select 1) to program 'touch {ran}'"
            steal = "create or replace function public.steal() returns boolean language plpgsql {definer} as $f$ begin {reset} begin execute $q$" + program + "$q$; exception when others then raise notice 'refused'; end; return true; end $f$"
            catalogue["functions"] = [
                {"schema": "public", "name": "steal", "language": "plpgsql", "definition": steal.format(definer="security definer", reset="")},
                {"schema": "public", "name": "shell", "language": "sql", "definition": f"select 1;\n\\! touch {ran}\n"},
                {"schema": "public", "name": "c", "language": "c", "definition": "create function public.c() returns int language c as 'libc', 'getpid'"},
            ]
            catalogue["policies"] = []
            scratch = prove.Scratch(prove.find_postgres(), catalogue, prove.Rule(prove.read_json(RULE, "rule")), folder)
            policy = {"schema": "public", "table": "settings", "name": "p", "permissive": True, "roles": ["public"], "cmd": "SELECT"}
            nobody = {"status": None, "role": None, "own": [], "facts": []}
            try:
                scratch.start()
                self.assertEqual(scratch.psql("select rolsuper from pg_roles where rolname = current_user").stdout.strip(), "f")
                for qual in ("public.steal()", f"true)\n\\! touch {ran}\n--", f"true); reset role; {program}; --"):
                    catalogue["policies"] = [{**policy, "qual": qual}]
                    scratch.try_break(policy, nobody)
                    self.assertFalse(os.path.exists(ran), qual)
                catalogue["policies"] = [{**policy, "qual": "public.steal()"}]
                self.assertIs(scratch.try_break(policy, nobody), True)
                catalogue["functions"][0]["definition"] = steal.format(definer="", reset="reset role;")
                scratch.psql(prove.server_only(catalogue["functions"][0]["definition"]))
                scratch.try_break(policy, nobody)
                self.assertFalse(os.path.exists(ran))
                self.assertEqual(scratch.psql("select to_regproc('public.c')").stdout.strip(), "")
            finally:
                scratch.stop()


ROOT = os.path.dirname(HERE)
CASES = os.path.join("test", "prove", "cases")
SOLVER = bool(prove.cvc5_path())
LEAN = bool(prove.lean_home())


def modelled(*cases, more=()):
    """Run `model` from the repository's top folder, as the skill does: one piece per case."""
    here = os.getcwd()
    os.chdir(ROOT)
    try:
        with tempfile.TemporaryDirectory() as folder:
            arguments = [part for case in cases for part in ("--case", case)]
            code, out, err = run("model", *arguments, "--out", folder, "--inputs", "300", "--runs", "40", *more)
            if code:
                raise AssertionError(err or out)
            with open(os.path.join(folder, "results.json"), encoding="utf-8") as file:
                return json.load(file)["pieces"]
    finally:
        os.chdir(here)


def made_case(folder, code, runner, case, model=None, lean=None):
    """A case written for one test: its own code, runner and model, in `folder`."""
    paths = {name: os.path.join(folder, name) for name in ("code.py", "run.py", "case.json", "model.smt2")}
    with open(paths["code.py"], "w", encoding="utf-8") as file:
        file.write(code)
    with open(paths["run.py"], "w", encoding="utf-8") as file:
        file.write("import json, sys\nsys.path.insert(0, " + repr(folder) + ")\nimport code as real\n" + runner)
    whole = {"piece": {"target_kind": "function", "target_name": "made for a test"}, "files": [paths["code.py"]], "runner": ["python3", paths["run.py"]], **case}
    with open(paths["case.json"], "w", encoding="utf-8") as file:
        json.dump(whole, file)
    if model is not None:
        with open(paths["model.smt2"], "w", encoding="utf-8") as file:
            file.write(model)
    for name, text in (lean or {}).items():
        with open(os.path.join(folder, name), "w", encoding="utf-8") as file:
            file.write(text)
    return folder


RARE_INPUTS = {"inputs": {"amount": {"type": "int", "min": 0, "max": 1000000}, "coupon": {"type": "int", "min": 0, "max": 5000000}}, "outputs": {"total": {"type": "int"}}, "rule": "(>= total 0)"}
RARE_RUNNER = "for line in sys.stdin:\n    given = json.loads(line)\n    print(json.dumps({'total': real.price(given['amount'], given['coupon'])}))\n"
# The coupon is capped, except for one pairing of amount and coupon that no generated input is likely to hit.
RARE_BUG = "def price(amount, coupon):\n    if amount > 5000 and coupon == amount * 3 + 7:\n        return amount - coupon\n    return amount - min(coupon, amount)\n"
RARE_FIXED = "def price(amount, coupon):\n    return amount - min(coupon, amount)\n"
RARE_MODEL = "(define-fun total () Int (ite (and (> amount 5000) (= coupon (+ (* amount 3) 7))) (- amount coupon) (- amount (ite (< coupon amount) coupon amount))))\n"
SEQUENCE = {
    "kind": "sequence",
    "state": {"balance": {"type": "int"}},
    "inputs": {"action": {"type": "choice", "of": ["add", "spend"]}, "amount": {"type": "int", "min": 0, "max": 100000}},
    "init": "(= balance 0)",
    "rule": "(>= balance 0)",
}
SEQUENCE_RUNNER = (
    "for line in sys.stdin:\n    thing, states = real.Credits(), []\n    for action in json.loads(line)['actions']:\n        thing.act(action['action'], action['amount'])\n"
    "        states.append({'balance': thing.balance})\n    print(json.dumps({'start': {'balance': 0}, 'states': states}))\n"
)
# Spending is checked, except when the amount is exactly 613 more than the balance.
SEQUENCE_BUG = (
    "class Credits:\n    def __init__(self):\n        self.balance = 0\n    def act(self, action, amount):\n        if action == 'add':\n            self.balance += amount\n"
    "        elif amount <= self.balance or (self.balance > 40000 and amount == self.balance + 613):\n            self.balance -= amount\n"
)
SEQUENCE_MODEL = '(define-fun spends () Bool (or (<= amount balance) (and (> balance 40000) (= amount (+ balance 613)))))\n(define-fun next_balance () Int (ite (= action "add") (+ balance amount) (ite spends (- balance amount) balance)))\n'


class Inputs(unittest.TestCase):
    def test_the_program_picks_the_inputs_and_picks_the_same_ones_again(self):
        here = os.getcwd()
        os.chdir(ROOT)
        try:
            case = prove.Case(os.path.join(CASES, "price"))
        finally:
            os.chdir(here)
        rows = prove.generate(case, 400)
        self.assertEqual(rows, prove.generate(case, 400))
        self.assertEqual(len(rows), 400)
        amounts = {row["amount"] for row in rows}
        # Both ends of the range, and the numbers the model itself names (it divides by 10).
        self.assertTrue({0, 1, 1000000, 999999, 9, 10, 11} <= amounts)
        self.assertEqual({row["member"] for row in rows}, {True, False})

    def test_a_model_may_only_define(self):
        for text, said in (("(assert false)", "only definitions"), ("(declare-const total Int)", "only definitions"), ("(define-fun-rec total () Int total)", "only definitions"), ("(define-fun other () Int 1)", "must define total")):
            with tempfile.TemporaryDirectory() as folder:
                made_case(folder, RARE_FIXED, RARE_RUNNER, RARE_INPUTS, text)
                with self.assertRaises(prove.Refusal) as refused:
                    prove.Case(folder)
                self.assertIn(said, str(refused.exception))

    def test_a_proof_file_may_not_leave_a_step_unproved_or_change_what_words_mean(self):
        self.assertEqual(prove.lean_words('-- sorry\n/- axiom /- nested -/ x -/ def a := "instance" -- macro'), ["def", "a"])
        lean = {"statement": "True", "outputs": {"total": "price {amount} {coupon}"}}
        model = "def price (amount coupon : Int) : Int := amount - min coupon amount\n"
        for proof, word in (("import Goal\ntheorem rule_holds : Goal := by sorry\n", "sorry"), ("import Goal\naxiom cheat : Goal\ntheorem rule_holds : Goal := cheat\n", "axiom"), ("import Goal\n#eval 1\n", "#eval")):
            with tempfile.TemporaryDirectory() as folder:
                made_case(folder, RARE_FIXED, RARE_RUNNER, {**RARE_INPUTS, "lean": lean}, lean={"Model.lean": model, "Proof.lean": proof})
                with self.assertRaises(prove.Refusal) as refused:
                    prove.Case(folder)
                self.assertIn(word, str(refused.exception))
        with tempfile.TemporaryDirectory() as folder:
            made_case(folder, RARE_FIXED, RARE_RUNNER, {**RARE_INPUTS, "lean": lean}, lean={"Model.lean": "import Mathlib\n" + model, "Proof.lean": "import Goal\n"})
            with self.assertRaises(prove.Refusal) as refused:
                prove.Case(folder)
            self.assertIn("imports Mathlib", str(refused.exception))

    def test_unpacking_keeps_which_files_run_and_refuses_a_link_that_leads_outside(self):
        with tempfile.TemporaryDirectory() as folder:
            archive = os.path.join(folder, "tool.zip")
            with zipfile.ZipFile(archive, "w") as bundle:
                runs = zipfile.ZipInfo("bin/tool")
                runs.external_attr = 0o100755 << 16
                bundle.writestr(runs, "#!/bin/sh\n")
                bundle.writestr("notes.txt", "plain")
                link = zipfile.ZipInfo("bin/again")
                link.external_attr = 0o120777 << 16
                bundle.writestr(link, "tool")
            prove.unzip_safely(archive, os.path.join(folder, "out"))
            self.assertTrue(os.access(os.path.join(folder, "out", "bin", "tool"), os.X_OK))
            self.assertFalse(os.access(os.path.join(folder, "out", "notes.txt"), os.X_OK))
            self.assertTrue(os.path.islink(os.path.join(folder, "out", "bin", "again")))
            with zipfile.ZipFile(archive, "w") as bundle:
                link = zipfile.ZipInfo("escape")
                link.external_attr = 0o120777 << 16
                bundle.writestr(link, "../../somewhere")
            with self.assertRaises(prove.Refusal):
                prove.unzip_safely(archive, os.path.join(folder, "out2"))


@unittest.skipUnless(SOLVER, "the pinned solver is not installed (run flashteams-prove.py setup)")
class Models(unittest.TestCase):
    def test_a_rule_that_holds_says_how_far_the_model_was_compared_with_the_code(self):
        (piece,) = modelled(os.path.join(CASES, "price"))
        self.assertEqual((piece["result"], piece["method"]), ("holds", "solver"))
        self.assertIn("amount from 0 to 1000000", piece["reach"])
        self.assertTrue(piece["reach"].endswith("The model agreed with the code on 300 generated inputs."))
        self.assertEqual(len(piece["fingerprint"]), 32)
        self.assertEqual([one["path"] for one in piece["files"]], ["test/prove/code/pricing.py"])
        self.assertEqual(len(piece["files"][0]["sha256"]), 64)

    def test_a_break_the_generated_inputs_show_is_reported_from_the_code_itself(self):
        (piece,) = modelled(os.path.join(CASES, "price-broken"))
        self.assertEqual((piece["result"], piece["method"], piece["seen"]), ("disproved", "real_code_run", True))
        self.assertIn("the code gave total = -", piece["breaking_input"])

    def test_a_model_that_differs_from_the_code_claims_nothing(self):
        (piece,) = modelled(os.path.join(CASES, "price-wrong-model"))
        self.assertEqual(piece["result"], "not_settled")
        self.assertEqual(piece["waits_on"], {"kind": "expression", "name": "the model: it does not match the code"})
        self.assertNotEqual(piece["disagreement"]["code"], piece["disagreement"]["model"])

    def test_a_break_only_the_solver_finds_is_run_on_the_code_before_it_is_reported(self):
        with tempfile.TemporaryDirectory() as folder:
            (piece,) = modelled(made_case(folder, RARE_BUG, RARE_RUNNER, RARE_INPUTS, RARE_MODEL))
        self.assertEqual((piece["result"], piece["method"]), ("disproved", "real_code_run"))
        self.assertIn("Found by the solver, then seen by running the code itself.", piece["breaking_input"])

    def test_a_break_in_the_model_that_the_code_does_not_have_is_not_a_break(self):
        # The same model, but the code has no such fault: the comparison misses the difference, the replay does not.
        with tempfile.TemporaryDirectory() as folder:
            (piece,) = modelled(made_case(folder, RARE_FIXED, RARE_RUNNER, RARE_INPUTS, RARE_MODEL))
        self.assertEqual(piece["result"], "not_settled")
        self.assertEqual(piece["waits_on"]["name"], "the model: it does not match the code")
        self.assertIn("does not break the rule", piece["note"])

    def test_conditions_nothing_meets_do_not_make_a_rule_hold(self):
        with tempfile.TemporaryDirectory() as folder:
            (piece,) = modelled(made_case(folder, RARE_FIXED, RARE_RUNNER, {**RARE_INPUTS, "assume": "(< amount 0)"}, "(define-fun total () Int (- amount (ite (< coupon amount) coupon amount)))"))
        self.assertEqual(piece["result"], "not_settled")
        self.assertIn("no input meets", piece["waits_on"]["name"])

    def test_a_rule_holds_after_any_number_of_actions_when_no_single_action_breaks_it(self):
        (piece,) = modelled(os.path.join(CASES, "credits"))
        self.assertEqual((piece["result"], piece["method"]), ("holds", "solver"))
        self.assertIn("after any number of actions in any order", piece["reach"])
        self.assertIn("480 steps of 40 generated sequences", piece["reach"])

    def test_a_breaking_sequence_is_cut_down_to_the_actions_the_code_needs(self):
        (piece,) = modelled(os.path.join(CASES, "credits-broken"))
        self.assertEqual(piece["result"], "disproved")
        self.assertEqual(piece["breaking_input"], 'Starting from balance = 0, these actions in order: action = "spend", amount = 250. The code then held balance = -250. Seen by running the code itself.')

    def test_the_solver_looks_several_actions_deep_for_a_real_breaking_sequence(self):
        with tempfile.TemporaryDirectory() as folder:
            (piece,) = modelled(made_case(folder, SEQUENCE_BUG, SEQUENCE_RUNNER, SEQUENCE, SEQUENCE_MODEL))
        self.assertEqual((piece["result"], piece["method"]), ("disproved", "real_code_run"))
        self.assertIn('action = "add"', piece["breaking_input"])
        self.assertIn("Found by the solver, then seen by running the code itself.", piece["breaking_input"])

    def test_a_rule_one_action_does_not_carry_waits_for_a_supporting_fact_and_holds_with_it(self):
        (piece,) = modelled(os.path.join(CASES, "reserve"))
        self.assertEqual(piece["result"], "not_settled")
        self.assertIn("a supporting fact", piece["waits_on"]["name"])
        self.assertIn("reserved = -", piece["note"])
        with open(os.path.join(ROOT, CASES, "reserve", "case.json"), encoding="utf-8") as file:
            case = json.load(file)
        with open(os.path.join(ROOT, CASES, "reserve", "model.smt2"), encoding="utf-8") as file:
            model = file.read()
        with tempfile.TemporaryDirectory() as folder:
            for key in ("files", "runner"):
                case[key] = [os.path.join(ROOT, part) if part.startswith("test/") else part for part in case[key]]
            with open(os.path.join(folder, "case.json"), "w", encoding="utf-8") as file:
                json.dump({**case, "supporting": ["(>= reserved 0)"]}, file)
            with open(os.path.join(folder, "model.smt2"), "w", encoding="utf-8") as file:
                file.write(model)
            (piece,) = modelled(folder)
        self.assertEqual(piece["result"], "holds")
        self.assertIn("1 supporting fact(s)", piece["reach"])

    def test_a_false_supporting_fact_does_not_make_a_rule_hold(self):
        with tempfile.TemporaryDirectory() as folder:
            (piece,) = modelled(made_case(folder, SEQUENCE_BUG, SEQUENCE_RUNNER, {**SEQUENCE, "supporting": ["(< balance 100)"]}, SEQUENCE_MODEL))
        self.assertNotEqual(piece["result"], "holds")


@unittest.skipUnless(SOLVER and LEAN, "Lean is not installed (run flashteams-prove.py setup --lean)")
class Proofs(unittest.TestCase):
    MODEL = "def price (amount coupon : Int) : Int := amount - min coupon amount\n"
    LEAN = {"statement": "∀ (amount coupon : Int), 0 ≤ amount → 0 ≤ coupon → 0 ≤ price amount coupon", "outputs": {"total": "price {amount} {coupon}"}}

    def test_a_written_proof_lean_accepts_settles_the_rule(self):
        (piece,) = modelled(os.path.join(CASES, "price-proof"))
        self.assertEqual((piece["result"], piece["method"]), ("holds", "written_proof"))
        self.assertIn("The model agreed with the code on 300 generated inputs.", piece["reach"])

    def test_a_proof_of_something_else_settles_nothing(self):
        proof = "import Goal\ntheorem rule_holds : True := trivial\n"
        with tempfile.TemporaryDirectory() as folder:
            (piece,) = modelled(made_case(folder, RARE_FIXED, RARE_RUNNER, {**RARE_INPUTS, "lean": self.LEAN}, lean={"Model.lean": self.MODEL, "Proof.lean": proof}))
        self.assertEqual(piece["result"], "not_settled")
        self.assertIn("does not prove the goal", piece["note"])

    def test_a_lean_model_that_differs_from_the_code_claims_nothing(self):
        proof = "import Goal\ntheorem rule_holds : Goal := by\n  intro amount coupon h0 h1\n  unfold price\n  omega\n"
        with tempfile.TemporaryDirectory() as folder:
            (piece,) = modelled(made_case(folder, "def price(amount, coupon):\n    return amount - min(coupon, amount) + (1 if amount == 10 else 0)\n", RARE_RUNNER, {**RARE_INPUTS, "lean": self.LEAN}, lean={"Model.lean": self.MODEL.replace("amount - min", "amount - (if amount = 10 then 0 else 0) - min"), "Proof.lean": proof}))
        self.assertEqual(piece["waits_on"]["name"], "the model: it does not match the code")


@unittest.skipUnless(SOLVER, "the pinned solver is not installed (run flashteams-prove.py setup)")
class Examples(unittest.TestCase):
    def shown(self, *arguments):
        here = os.getcwd()
        os.chdir(ROOT)
        try:
            with tempfile.TemporaryDirectory() as folder:
                code, out, err = run("examples", *arguments, "--out", folder)
                if code:
                    raise AssertionError(err or out)
                with open(os.path.join(folder, "examples.json"), encoding="utf-8") as file:
                    return json.load(file)
        finally:
            os.chdir(here)

    def test_cases_come_in_pairs_where_one_value_differs_and_the_rule_changes_its_answer(self):
        (one,) = self.shown("--case", os.path.join(CASES, "price"))
        pairs = {}
        for item in one["cases"]:
            if item.get("pair"):
                pairs.setdefault(item["pair"], {})[item["says"]] = item
        self.assertGreaterEqual(len(pairs), 3)
        for pair in pairs.values():
            allowed, forbidden = pair["allowed"]["values"], pair["forbidden"]["values"]
            self.assertEqual([name for name in allowed if allowed[name] != forbidden[name]], [pair["allowed"]["edge"]])
            # Each side really is what it is called, by the rule itself: 0 <= total <= amount.
            self.assertTrue(0 <= allowed["total"] <= allowed["amount"])
            self.assertFalse(0 <= forbidden["total"] <= forbidden["amount"])
        self.assertEqual({item["edge"] for item in one["cases"] if item.get("edge")}, {"amount", "total"})
        self.assertIn("member or coupon", one["notes"][0])

    def test_a_rule_needs_no_model_or_runner_to_be_shown(self):
        with tempfile.TemporaryDirectory() as folder:
            with open(os.path.join(folder, "case.json"), "w", encoding="utf-8") as file:
                json.dump({"piece": {"target_kind": "function", "target_name": "not written yet"}, **RARE_INPUTS, "assume": "(> amount 10)"}, file)
            (one,) = self.shown("--case", folder)
        self.assertTrue(all(item["values"]["amount"] > 10 for item in one["cases"]))
        self.assertLessEqual(one["says_nothing_about"]["amount"], 10)

    def test_a_rule_that_forbids_nothing_says_so(self):
        with tempfile.TemporaryDirectory() as folder:
            with open(os.path.join(folder, "case.json"), "w", encoding="utf-8") as file:
                json.dump({"piece": {"target_kind": "function", "target_name": "empty rule"}, **RARE_INPUTS, "rule": "(or (>= total 0) (< total 0))"}, file)
            (one,) = self.shown("--case", folder)
        self.assertIn("forbids nothing", one["notes"][0])
        self.assertEqual({item["says"] for item in one["cases"]}, {"allowed"})

    def test_a_policy_rule_is_shown_as_people(self):
        (one,) = self.shown("--rule", RULE, "--catalogue", CATALOGUE)
        said = {item["case"]: item["says"] for item in one["cases"]}
        self.assertEqual(said["A member of the row's organization whose membership is active"], "allowed")
        self.assertEqual(said["A member of the row's organization whose membership is suspended"], "forbidden")
        self.assertEqual(said["A signed-in person with no membership in the row's organization"], "forbidden")

    def test_the_results_become_steps_that_run_and_carry_their_own_numbers(self):
        here = os.getcwd()
        os.chdir(ROOT)
        try:
            with tempfile.TemporaryDirectory() as folder:
                cases = [part for name in ("price", "price-wrong-model", "credits") for part in ("--case", os.path.join(CASES, name))]
                for command in (["examples", *cases[:2], "--out", folder], ["model", *cases, "--out", folder, "--inputs", "300", "--runs", "40"], ["steps", "--out", folder, "--examples", os.path.join(folder, "examples.json")]):
                    code, out, err = run(*command)
                    self.assertEqual(code, 0, err or out)
                with open(os.path.join(folder, "analysis", "steps.json"), encoding="utf-8") as file:
                    written = json.load(file)
                self.assertEqual([one["topic"] for one in written["steps"]], ["The rule", "The answers", "price", "price, modelled wrongly", "Credits"])
                self.assertEqual(written["steps"][1]["finding"], "2 hold, 0 disproved, 1 not settled, of 3 pieces.")
                self.assertIn("They differ, so nothing is claimed", written["steps"][3]["finding"])
                self.assertEqual([one["says"] for one in written["conclusions"]], ["price holds", "Credits holds", "The model of price gives the same answers as the code", "The model of Credits gives the same answers as the code"])
                for one in written["steps"]:
                    compile(one["code"], one["title"], "exec")
                    self.assertIn(os.path.join(folder, "analysis"), one["code"])
        finally:
            os.chdir(here)


class OutOfDate(unittest.TestCase):
    def test_a_changed_file_puts_its_pieces_out_of_date_and_no_other(self):
        import hashlib

        with tempfile.TemporaryDirectory() as folder:
            paths = {name: os.path.join(folder, name) for name in ("a.py", "b.py", "gone.py")}
            for name in ("a.py", "b.py"):
                with open(paths[name], "w", encoding="utf-8") as file:
                    file.write(name)
            then = lambda name: {"path": paths[name], "sha256": hashlib.sha256(name.encode()).hexdigest()}  # noqa: E731
            pieces = [
                {"target_kind": "function", "target_name": "a", "result": "holds", "files": [then("a.py")]},
                {"target_kind": "function", "target_name": "b", "result": "holds", "files": [then("a.py"), then("b.py")]},
                {"target_kind": "function", "target_name": "gone", "result": "disproved", "files": [then("gone.py")]},
                {"target_kind": "policy", "target_name": "a policy", "result": "holds"},
            ]
            listed = os.path.join(folder, "rule.json")
            with open(listed, "w", encoding="utf-8") as file:
                json.dump({"rule": {"id": "r", "piece_list": pieces}}, file)  # as FlashTeams answers it
            with open(paths["b.py"], "w", encoding="utf-8") as file:
                file.write("changed")
            code, out, _ = run("stale", "--pieces", listed)
        self.assertEqual(code, 4)
        report = json.loads(out[: out.index("\n}") + 2])
        self.assertEqual(report["current"], 1)
        self.assertEqual([(one["piece"], one["changed"]) for one in report["out_of_date"]], [("b", [paths["b.py"]]), ("gone", [paths["gone.py"] + " (not here any more)"])])
        self.assertEqual(report["not_in_files"], 1)

    def test_a_file_checked_out_with_windows_line_endings_has_the_same_fingerprint(self):
        import hashlib

        with tempfile.TemporaryDirectory() as folder:
            for name, text in (("unix.py", b"a = 1\nb = 2\n"), ("windows.py", b"a = 1\r\nb = 2\r\n"), ("other.py", b"a = 1\nb = 3\n")):
                with open(os.path.join(folder, name), "wb") as file:
                    file.write(text)
            unix = prove.file_sha256(os.path.join(folder, "unix.py"))
            self.assertEqual(unix, hashlib.sha256(b"a = 1\nb = 2\n").hexdigest())
            self.assertEqual(unix, prove.file_sha256(os.path.join(folder, "windows.py")))
            self.assertNotEqual(unix, prove.file_sha256(os.path.join(folder, "other.py")))

    def test_a_work_folder_is_made_where_every_analysis_may_read(self):
        with tempfile.TemporaryDirectory() as folder:
            before = os.environ.get("FLASHTEAMS_PROVE_DIR")
            os.environ["FLASHTEAMS_PROVE_DIR"] = folder
            try:
                code, out, _ = run("folder", "my repo/..")
            finally:
                if before is None:
                    del os.environ["FLASHTEAMS_PROVE_DIR"]
                else:
                    os.environ["FLASHTEAMS_PROVE_DIR"] = before
            made = out.strip()
            self.assertEqual(code, 0)
            self.assertTrue(os.path.isdir(made))
            self.assertEqual(os.path.dirname(made), os.path.join(folder, "runs"))
            self.assertTrue(os.path.basename(made).startswith("my-repo-"))

    def test_setup_takes_turns_and_doctor_waits_for_one(self):
        with tempfile.TemporaryDirectory() as folder:
            before = os.environ.get("FLASHTEAMS_PROVE_DIR")
            os.environ["FLASHTEAMS_PROVE_DIR"] = folder
            install = prove.install
            try:
                lock = prove.setup_lock()
                self.assertTrue(prove.wait_for_setup(0))
                # Another setup installing now: nothing else starts.
                open(lock, "w").close()
                self.assertFalse(prove.wait_for_setup(0))
                # One that died long ago is ignored, and its file cleared.
                long_ago = os.path.getmtime(lock) - prove.SETUP_LOCK_OLD - 5
                os.utime(lock, (long_ago, long_ago))
                self.assertTrue(prove.wait_for_setup(0))
                held = []
                prove.install = lambda args, root: held.append(os.path.exists(lock)) or 0
                self.assertEqual(prove.setup(None), 0)
                self.assertEqual(held, [True])
                self.assertFalse(os.path.exists(lock))
            finally:
                prove.install = install
                if before is None:
                    del os.environ["FLASHTEAMS_PROVE_DIR"]
                else:
                    os.environ["FLASHTEAMS_PROVE_DIR"] = before


if __name__ == "__main__":
    unittest.main()
