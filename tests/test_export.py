"""The export payloads must satisfy the specs they claim to follow.

pipeline/40_export.py emits two wire formats. Both are open specs with rules a
backend enforces on arrival, so the rules belong in a test rather than in a
comment.

The two rules that caught real defects while writing this file:

  - OTLP timestamps are nanoseconds. Computing them as a float loses the last
    three digits at 2026 magnitudes, so the arithmetic must stay integer.
  - CloudEvents optional attributes are omitted when unset, never sent as null.

These tests read the published Parquet. They skip when it is missing, because
a checkout without a build has nothing to export.
"""
import pathlib
import re
import runpy
import types

import pytest

from helpers import Recording

ROOT = pathlib.Path(__file__).resolve().parents[1]
CURATED = ROOT / "warehouse" / "curated"

pytestmark = pytest.mark.skipif(
    not (CURATED / "session_summary.parquet").exists(),
    reason="curated Parquet is missing, run ./demo.sh build first",
)


@pytest.fixture(scope="module")
def export():
    """The exporter, run by path because its name starts with a digit."""
    return types.SimpleNamespace(**runpy.run_path(str(ROOT / "pipeline" / "40_export.py")))


@pytest.fixture(scope="module")
def con(export):
    import duckdb
    return duckdb.connect()


# --------------------------------------------------------------------------
# Timestamps
# --------------------------------------------------------------------------
def test_epoch_millis_convert_to_exact_nanoseconds(export):
    """An epoch millisecond count scales by exactly one million."""
    assert export._nanos(1788101938203) == "1788101938203000000"


def test_otlp_log_timestamps_are_digit_strings(export, con):
    """proto3 JSON maps 64 bit integers to strings, not numbers."""
    records = export.build_otlp_logs(con)["resourceLogs"][0]["scopeLogs"][0]["logRecords"]
    assert records, "no log records built"
    for record in records:
        value = record["timeUnixNano"]
        assert isinstance(value, str)
        assert value.isdigit()


# --------------------------------------------------------------------------
# OTLP identifiers
# --------------------------------------------------------------------------
def test_trace_and_span_ids_are_hex_of_the_required_length(export, con):
    """OTLP/JSON wants a 32 character trace id and a 16 character span id."""
    payload, _ = export.build_otlp_traces(con)
    spans = payload["resourceSpans"][0]["scopeSpans"][0]["spans"]
    assert spans, "no spans built"
    for span in spans:
        assert re.fullmatch(r"[0-9a-f]{32}", span["traceId"])
        assert re.fullmatch(r"[0-9a-f]{16}", span["spanId"])


def test_ids_are_deterministic_across_runs(export, con):
    """The same row must map to the same id, so two exports can be diffed."""
    first, _ = export.build_otlp_traces(con)
    second, _ = export.build_otlp_traces(con)
    ids = [s["spanId"] for s in first["resourceSpans"][0]["scopeSpans"][0]["spans"]]
    again = [s["spanId"] for s in second["resourceSpans"][0]["scopeSpans"][0]["spans"]]
    assert ids == again


def test_span_id_collisions_are_reported_not_hidden(export, con):
    """A collision means two spans rows share a key. If one ever appears, the
    exporter has to say how many rows it affects. Silence would be worse."""
    payload, collisions = export.build_otlp_traces(con)
    spans = payload["resourceSpans"][0]["scopeSpans"][0]["spans"]
    children = [s for s in spans if "parentSpanId" in s]
    distinct = len({s["spanId"] for s in children})
    assert collisions == len(children) - distinct


def test_no_span_ids_collide(export, con):
    """event_id splits the two trace summaries one beat can drain, so each one
    becomes its own trace and no section appears twice inside one."""
    _, collisions = export.build_otlp_traces(con)
    assert collisions == 0


def test_every_child_span_points_at_a_root_in_the_same_trace(export, con):
    payload, _ = export.build_otlp_traces(con)
    spans = payload["resourceSpans"][0]["scopeSpans"][0]["spans"]
    roots = {(s["traceId"], s["spanId"]) for s in spans if "parentSpanId" not in s}
    for span in spans:
        if "parentSpanId" in span:
            assert (span["traceId"], span["parentSpanId"]) in roots


# --------------------------------------------------------------------------
# CloudEvents
# --------------------------------------------------------------------------
def test_cloudevents_carry_every_required_attribute(export, con):
    """specversion, type and source are required by the 1.0 JSON format."""
    events = export.build_cloudevents(con)
    assert events, "no events built"
    for event in events:
        assert event["specversion"] == "1.0"
        assert event["type"]
        assert event["source"]


def test_cloudevents_omit_unset_attributes_rather_than_sending_null(export, con):
    """The regression: session_summary has no timestamp, so time was null."""
    for event in export.build_cloudevents(con):
        for key, value in event.items():
            assert value is not None, f"{event['type']} sent {key} as null"


def test_cloudevent_ids_are_unique(export, con):
    events = export.build_cloudevents(con)
    ids = [e["id"] for e in events]
    assert len(ids) == len(set(ids))


def test_the_metrics_report_flagged_records(export, con):
    """A flagged record writes no quarantine log, so the gauge is the signal a
    backend can alert on."""
    metrics = export.build_otlp_metrics(con)["resourceMetrics"][0]["scopeMetrics"][0]["metrics"]
    assert "flightdeck.records.flagged" in [m["name"] for m in metrics]


# --------------------------------------------------------------------------
# The payload set
# --------------------------------------------------------------------------
@pytest.mark.parametrize("fmt, signal, stems", [
    ("otlp", "all", ["otlp-logs", "otlp-traces", "otlp-metrics"]),
    ("otlp", "logs", ["otlp-logs"]),
    ("cloudevents", "all", ["cloudevents"]),
])
def test_each_format_builds_the_payloads_it_promises(export, con, fmt, signal, stems):
    payloads, _ = export.build(con, fmt, signal)
    assert [p["stem"] for p in payloads] == stems
    for payload in payloads:
        assert export._count(payload["body"]) > 0
        assert payload["media"]
        assert payload["path"]


def test_the_exporter_opens_no_socket():
    """The file promises no network call. Prove it imports nothing that could."""
    source = (ROOT / "pipeline" / "40_export.py").read_text(encoding="utf-8")
    for banned in ("import requests", "import socket", "import urllib",
                   "from urllib", "http.client"):
        assert banned not in source, f"{banned} would break the no-network promise"


def test_a_held_back_record_with_no_arrival_time_exports(export, warehouse_of, monkeypatch):
    """srv is the field it was held back for, so the log record has no time. An
    absent time is valid OTLP, and a crash would lose every other record."""
    recording = Recording()
    del recording.beat()["srv"]
    con = warehouse_of(recording)
    curated = pathlib.Path("warehouse/curated").resolve()
    curated.mkdir()
    con.execute((ROOT / "pipeline" / "25_publish.sql").read_text(encoding="utf-8"))
    monkeypatch.setitem(export.build_otlp_logs.__globals__, "CURATED", curated)
    [record] = export.build_otlp_logs(con)["resourceLogs"][0]["scopeLogs"][0]["logRecords"]
    assert "timeUnixNano" not in record
    assert record["body"] == {"stringValue": "srv IS NULL"}
