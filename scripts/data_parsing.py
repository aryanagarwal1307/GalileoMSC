"""Convert Galileo JATOS exports into pandas tables and CSV files.

Run: python scripts/data_parsing.py my_results.zip
The filename is looked up in data/ unless you supply an existing file path.
"""

import argparse
import json
from pathlib import Path, PurePosixPath
import re
import warnings
import zipfile

import pandas as pd


DATA_DIR = Path(__file__).resolve().parents[1] / "data"

# These identifiers and settings belong to the whole participant run.
CONTEXT_COLUMNS = [
    "participant_id", "run_id", "experiment_type", "prolific_pid",
    "prolific_study_id", "prolific_session_id", "jatos_study_id",
    "jatos_component_id", "jatos_batch_id", "jatos_worker_id",
    "jatos_study_result_id", "jatos_component_result_id",
    "assignment_method", "incongruent_probe_pair", "quota_key",
    "recruitment_probe_pairs", "recruitment_quota_per_pair",
    "researcher_preview", "jatos_study_state", "jatos_component_state",
    "jatos_study_title", "jatos_batch_title", "source_file", "source_member",
]


def read_json_documents(text, source):
    """Read one JSON document, JSON Lines, or consecutive JSON arrays."""
    decoder = json.JSONDecoder()
    remaining = text.strip()
    while remaining:
        try:
            document, end = decoder.raw_decode(remaining)
        except json.JSONDecodeError as error:
            raise ValueError(f"Invalid JSON in {source}: {error.msg}") from error
        yield document
        remaining = remaining[end:].lstrip()


def archive_metadata(metadata):
    """Look up JATOS IDs and completion states for each component result."""
    lookup = {}
    for study in metadata.get("data", []):
        for result in study.get("studyResults", []):
            for component in result.get("componentResults", []):
                key = (str(result["id"]), str(component["id"]))
                lookup[key] = {
                    "jatos_study_id": study.get("studyId"),
                    "jatos_study_title": study.get("studyTitle"),
                    "jatos_study_result_id": result["id"],
                    "jatos_worker_id": result.get("workerId"),
                    "jatos_batch_id": result.get("batchId"),
                    "jatos_batch_title": result.get("batchTitle"),
                    "jatos_study_state": result.get("studyState"),
                    "jatos_component_id": component.get("componentId"),
                    "jatos_component_result_id": component["id"],
                    "jatos_component_state": component.get("componentState"),
                }
    return lookup


def read_sources(path):
    """Read result data from a ZIP/JRZIP archive or a plain JSON/text export."""
    if path.suffix.lower() not in {".zip", ".jrzip"}:
        return [("", path.read_text(encoding="utf-8-sig"), {})]

    sources = []
    with zipfile.ZipFile(path) as archive:
        metadata = {}
        if "metadata.json" in archive.namelist():
            metadata = archive_metadata(json.loads(archive.read("metadata.json")))
        for name in sorted(archive.namelist()):
            parts = PurePosixPath(name).parts
            # Ignore uploaded files; only read a component's result data.
            if len(parts) < 3 or parts[-1] != "data.txt":
                continue
            study_match = re.fullmatch(r"study_result_(\d+)", parts[-3])
            # Actual JATOS exports use comp-result_; the documented layout
            # and older supported exports use comp_result_.
            component_match = re.fullmatch(r"comp[-_]result_(\d+)", parts[-2])
            if study_match is None or component_match is None:
                continue
            study_id = study_match.group(1)
            component_id = component_match.group(1)
            context = {
                "jatos_study_result_id": int(study_id),
                "jatos_component_result_id": int(component_id),
                **metadata.get((study_id, component_id), {}),
            }
            sources.append((name, archive.read(name).decode("utf-8-sig"), context))
    if not sources:
        raise ValueError("No component data.txt files found. Export JATOS results, not study assets.")
    return sources


def load_records(filename):
    """Load experiment records, keeping each run's identity and source."""
    path = Path(filename).expanduser()
    if not path.is_file() and not path.is_absolute() and len(path.parts) == 1:
        path = DATA_DIR / path
    records = []
    for member, text, context in read_sources(path):
        source = f"{path.name}:{member}" if member else path.name
        if not text.strip():
            warnings.warn(f"Skipping empty result data: {source}", stacklevel=2)
            continue
        for number, document in enumerate(read_json_documents(text, source), start=1):
            rows = document if isinstance(document, list) else [document]
            for row in rows:
                if not isinstance(row, dict) or "record_type" not in row:
                    raise ValueError(
                        f"{source}: expected Galileo jsPsych records with record_type. "
                        "Export result data or a results archive, not metadata alone."
                    )
                row = dict(row)
                for key, value in context.items():
                    if row.get(key) is None:
                        row[key] = value
                # A run is the analysis unit, even if someone participates twice.
                row["participant_id"] = str(row.get("run_id") or f"{source}#{number}")
                row["source_file"] = path.name
                row["source_member"] = member
                records.append(row)
    if not records:
        raise ValueError("No experiment records found in the export.")
    return records


def make_table(records):
    """Flatten nested objects into columns; keep lists as JSON in one cell."""
    table = pd.json_normalize(records, sep="_")
    if table.empty:
        return pd.DataFrame(columns=["participant_id", "record_type", "trial_number", "is_practice"])
    for column in table.columns:
        table[column] = table[column].map(
            lambda value: json.dumps(value, ensure_ascii=False)
            if isinstance(value, (list, dict)) else value
        )
    first = [column for column in CONTEXT_COLUMNS if column in table.columns]
    rest = [column for column in table.columns if column not in first]
    return table[first + rest].convert_dtypes()


def build_tables(records):
    """Create scene-trial, participant-summary, and all-record tables."""
    trials = []
    participants = {}
    for record in records:
        participant = participants.setdefault(record["participant_id"], {
            "participant_id": record["participant_id"],
            "n_main_trials": 0,
            "n_practice_trials": 0,
        })
        for key in CONTEXT_COLUMNS:
            if record.get(key) is not None:
                participant[key] = record[key]
        kind = record["record_type"]
        if kind == "scene_trial":
            trials.append(record)
            practice = record.get("is_practice") or record.get("trial_phase") == "practice"
            participant["n_practice_trials" if practice else "n_main_trials"] += 1
        elif kind in {"session", "consent", "debrief", "summary"}:
            for key, value in record.items():
                if key not in CONTEXT_COLUMNS and key != "record_type":
                    participant[f"{kind}_{key}"] = value
            if kind == "debrief":
                for answer in record.get("required_feedback", []):
                    participant[f"debrief_{answer['id']}"] = answer.get("answer")
    return {
        "trials": make_table(trials),
        "participants": make_table(list(participants.values())),
        "records": make_table(records),
    }


def parse_data(filename):
    """Return a dictionary of pandas DataFrames for use in analysis code."""
    return build_tables(load_records(filename))


def save_tables(tables, output_dir):
    """Save ordinary CSV files that pandas, R, Julia, or Excel can read."""
    output_dir = Path(output_dir)
    output_dir.mkdir(parents=True, exist_ok=True)
    for name, table in tables.items():
        path = output_dir / f"{name}.csv"
        table.to_csv(path, index=False)
        print(f"Saved {len(table)} rows: {path}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("filename", help="Filename in data/, or a path to a JATOS export.")
    parser.add_argument("--output", type=Path, help="Output folder (default: data/parsed/<filename stem>/).")
    args = parser.parse_args()
    try:
        tables = parse_data(args.filename)
        output_dir = args.output or DATA_DIR / "parsed" / Path(args.filename).stem
        save_tables(tables, output_dir)
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        parser.exit(1, f"Error: {error}\n")


if __name__ == "__main__":
    main()
