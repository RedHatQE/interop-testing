import pathlib
import tempfile
import textwrap

from acs_coverage_audit import extract_classification, audit


def _make_carrier(path: pathlib.Path, classification: str):
    content = textwrap.dedent(f"""\
        <?xml version="1.0" encoding="UTF-8"?>
        <testsuite name="lp-interop--ACS--OPP--stackrox-opp-readiness" tests="1" failures="0" errors="0" skipped="0">
          <testcase name="{classification}" classname="stackrox-opp-readiness"><skipped/></testcase>
        </testsuite>
        """)
    # For absent-by-design, carrier marks passed; for smoke we use same shape
    if classification == "acs-absent-by-design":
        content = textwrap.dedent(f"""\
            <?xml version="1.0" encoding="UTF-8"?>
            <testsuite name="lp-interop--ACS--OPP--stackrox-opp-readiness" tests="10" failures="0" errors="0" skipped="6">
              <testcase name="{classification}" classname="stackrox-opp-readiness"></testcase>
            </testsuite>
            """)
    path.write_text(content)


def test_audit_pass_absent_by_design():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-absent-by-design")
        _make_carrier(s, "acs-absent-by-design")
        rc = audit("absent-by-design", r, s)
        assert rc == 0


def test_audit_fail_disagreement():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-required-but-absent")
        _make_carrier(s, "acs-required-but-absent")
        rc = audit("absent-by-design", r, s)
        assert rc == 1


def test_audit_fail_unset_expectation():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-absent-by-design")
        _make_carrier(s, "acs-absent-by-design")
        rc = audit("", r, s)
        assert rc == 2


def test_audit_required_rejects_absent_design():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-absent-by-design")
        _make_carrier(s, "acs-absent-by-design")
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_required_rejects_absent_design_in_smoke_only():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-required-but-absent")
        _make_carrier(s, "acs-absent-by-design")
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_required_accepts_matching_posture():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-required-but-absent")
        _make_carrier(s, "acs-required-but-absent")
        rc = audit("required", r, s)
        assert rc == 0


def test_audit_required_rejects_missing_carriers():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-required-but-absent")
        # smoke carrier missing entirely
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_required_rejects_unparseable_carrier():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-required-but-absent")
        s.write_text("<?xml version=\"1.0\"?><testsuite><testcase")
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_required_rejects_no_classification():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-required-but-absent")
        _make_carrier(s, "acs-something-else")
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_required_rejects_multiple_classification():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-required-but-absent")
        content = textwrap.dedent("""\
            <?xml version=\"1.0\" encoding=\"UTF-8\"?>
            <testsuite name=\"s\" tests=\"2\" failures=\"0\" errors=\"0\" skipped=\"0\">
              <testcase name=\"acs-required-but-absent\" classname=\"s\"></testcase>
              <testcase name=\"acs-absent-by-design\" classname=\"s\"></testcase>
            </testsuite>
            """)
        s.write_text(content)
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_required_accepts_present_posture():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-present")
        _make_carrier(s, "acs-present")
        rc = audit("required", r, s)
        assert rc == 0


def test_audit_absent_by_design_rejects_present_posture():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-present")
        _make_carrier(s, "acs-present")
        rc = audit("absent-by-design", r, s)
        assert rc == 1


def test_audit_required_rejects_indeterminate_posture():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-state-indeterminate")
        _make_carrier(s, "acs-present")
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_required_rejects_env_invalid_posture():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-present")
        _make_carrier(s, "acs-env-invalid")
        rc = audit("required", r, s)
        assert rc == 1


def test_audit_absent_by_design_rejects_missing_carriers():
    with tempfile.TemporaryDirectory() as td:
        r = pathlib.Path(td) / "readiness.xml"
        s = pathlib.Path(td) / "smoke.xml"
        _make_carrier(r, "acs-absent-by-design")
        rc = audit("absent-by-design", r, s)
        assert rc == 1
