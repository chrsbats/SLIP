"""Reconcile collected Python nodes with shared and native assertion evidence.

Run after verify_functional.py and the two pytest probe runs. A missing,
failed, or Python-only probe never establishes a native pass.
"""
from collections import Counter
import argparse
from functools import cache
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[2]
MODES = ('debug', 'release')

BOUNDARIES = {
    'test_new_process_reuses_content_across_paths_and_reattaches_path':
        'test_new_process_hits_shared_content_without_constructing_parser[{}]',
    'test_concurrent_processes_compile_shared_cold_content_once':
        'test_concurrent_processes_parse_shared_cold_content_once[{}]',
    'test_shutdown_cancels_jobs_waits_for_cleanup_and_closes_owned_resources':
        'test_cancellation_cleanup_and_queued_work[{}-shutdown]',
    'test_job_concurrency_is_bounded_and_queued_cancellation_does_not_run':
        'test_cancellation_cleanup_and_queued_work[{}-bounded]',
    'test_disabled_submission_fails_before_target_resolution_or_metadata':
        'test_session_reuse_and_worker_free_opt_out[{}-optout]',
    'test_opt_out_runs_scripts_hosts_and_public_modules_without_worker':
        'test_session_reuse_and_worker_free_opt_out[{}-optout]',
}
for mode, cases in {
    'native': ('test_native_async_operations_use_worker_and_original_host_methods',
               'test_submission_binds_indexed_and_computed_native_operation_paths',
               'test_async_operation_forms_and_exception_results'),
    'reentry': ('test_worker_cannot_execute_slip_or_block_on_foreground_http',
                'test_worker_reentry_cannot_evaluate_metadata_or_modules',
                'test_worker_reentry_does_not_call_borrowed_sync_http_transport'),
    'cleanup': ('test_worker_startup_failure_propagates_and_joins_thread',),
    'reject': ('test_submission_rejects_slip_code_and_sync_calls_without_running_them',
               'test_async_function_forms_fail_without_starting',
               'test_async_host_gateways_fail_without_loading',
               'test_async_marked_method_is_rejected_and_keeps_original_identity',
               'test_mechanics_never_enter_the_io_worker'),
}.items():
    for case in cases:
        BOUNDARIES[case] = 'test_native_jobs_and_ownership[{}-' + mode + ']'

for case in ('test_default_http_client_is_reused_and_runner_owned',
             'test_disabled_background_client_closes_when_context_exits_on_error',
             'test_async_http_client_is_rejected_before_any_request',
             'test_http_exhausted_transport_error_is_protocol_failure',
             'test_http_payload_reference_text_fallback_is_explicit',
             'test_http_retries_use_native_blocking_backoff',
             'test_module_fetch_observes_target_changed_by_ancestry_lookup'):
    BOUNDARIES[case] = 'test_native_http_ownership_and_failures[{}]'

ETCHER = {
    'test_persistent_graph_and_saved_views',
    'test_nested_persistent_scopes_dispatch_and_link_without_conversion',
    'test_scope_metadata_identity_survives_native_ingestion',
    'test_runtime_scopes_persist_as_native_data',
    'test_scope_constructs_on_a_persistent_mapping_in_place',
}

PYTHON = {
    'test_member_reflection_tracks_custom_equality_during_marker_lookup':
        'Python str subclass mutates __eq__ during dict.get; native keys have fixed equality',
    'test_runtime_resources_are_available': 'importlib.resources package layout',
    'test_documentation_python_example_parses': 'Python syntax in documentation',
    'test_documentation_bash_example_parses': 'shell syntax in documentation',
    'test_documentation_json_example_parses': 'JSON syntax in documentation',
    'test_benchmark_report_preloads_once_and_records_samples': 'Python benchmark harness',
    'test_report_records_all_implementations_and_samples': 'standalone Python reducer benchmark report',
    'test_interpreter_has_no_async_or_scheduler_path': 'Python AST and import inspection',
}

# Exact assertion names. A test covering multiple parameters must exercise
# each variant, including its setup and failure conditions.
EQUIVALENTS = {
    'test_hidden_object_does_not_read_missing_stats': (
        'test_workloads.nim', 'zero and smaller inputs retain ordinary loop behavior'),
    'test_workloads_match_python_and_preserve_inputs': (
        'test_workloads.nim', 'all three real workload algorithms retain results inputs and effects',
        'zero and smaller inputs retain ordinary loop behavior', 'raw and bound chain preserve inputs'),
    'test_last_updated_path_releases_superseded_artifact': (
        'test_code_cache.nim', 'content identity shares paths and releases artifacts after the last index moves'),
    'test_corrupt_artifacts_reparse_and_repair': (
        'test_code_cache.nim', 'corrupt and prepared artifacts reparse without restoring executable pointers'),
    'test_disk_cache_failure_keeps_isolated_memory_caching': (
        'test_code_cache.nim', 'disabled and unavailable disks retain isolated memory hits'),
    'test_revisiting_old_content_republishes_collected_memory_entry': (
        'test_code_cache.nim', 'publication failure remains retryable and old content is republished'),
    'test_failed_artifact_publication_still_loads_and_can_recover': (
        'test_code_cache.nim', 'publication failure remains retryable and old content is republished'),
    'test_benchmark_workloads_match_python_and_preserve_inputs': (
        'test_workloads.nim', 'all three real workload algorithms retain results inputs and effects',
        'zero and smaller inputs retain ordinary loop behavior'),
    'test_command_slip_closures_hydrate_without_parameter_name_collisions': (
        'test_public_api.nim', 'command adapters hydrate native host Scopes without name collisions or warm parsing'),
}


def route(node):
    path, test = node.split('::', 1)
    name = test.partition('[')[0]
    if path in ('tests/legacy/test_persistent_data.py', 'tests/test_metadata_cache.py') or name in ETCHER:
        return 'blocked', 'Etcher DB/RD/RL identity, persistence or invalidation'
    if name in PYTHON:
        return 'python', PYTHON[name]
    if name in BOUNDARIES:
        return 'boundary', [BOUNDARIES[name].format(mode) for mode in MODES]
    if test.startswith('test_invalid_fetched_module_can_be_retried_with_code[https:'):
        return 'boundary', [f'test_native_http_ownership_and_failures[{mode}]' for mode in MODES]
    if test.startswith('test_lazy_operands_do_not_compute_cells_or_fetch_resources[file-'):
        return 'native', ('test_code_cache.nim', 'lazy file operands read only when consumed')
    if test.startswith(('test_typed_stream_bytes[u64#[18446744073709551615]',
                        'test_invalid_stream_values_are_runtime_errors[i64#[9223372036854775808]')):
        return 'difference', ('test_execution_slice.nim',
                              'stream literals must fit a native integer before packing')
    if name in EQUIVALENTS:
        return 'native', EQUIVALENTS[name]
    for suite in ('test_migration.nim', 'test_call_boundaries.nim', 'test_host_identity.nim',
                  'test_binding.nim', 'test_direct_paths.nim', 'test_pop_core.nim',
                  'test_code_cache.nim', 'test_schema.nim', 'test_public_api.nim'):
        if name in assertions(suite):
            return 'native', (suite, name)
    return 'shared', node


@cache
def assertions(suite):
    text = (ROOT / 'nim/tests' / suite).read_text()
    return re.findall(r'^\s*test "([^"]+)":', text, re.M)


def read_probe(path):
    rows = [json.loads(line) for line in path.read_text().splitlines()]
    results = {node: (count, outcome) for node, count, outcome in rows}
    assert len(rows) == len(results), f'duplicate probe records in {path}'
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('collection', 'native', 'debug', 'release'):
        parser.add_argument(key, type=Path)
    parser.add_argument('output', type=Path, nargs='?',
                        default=ROOT / 'outputs/nim_conformance.json')
    args = parser.parse_args()
    nodes = [line for line in args.collection.read_text().splitlines() if line.startswith('tests/')]
    assert nodes and len(nodes) == len(set(nodes))
    probes = {mode: read_probe(getattr(args, mode)) for mode in MODES}
    native = json.loads(args.native.read_text())
    suites = {(s['mode'], s['suite']): s for s in native['suites']}
    records = {}
    for node in nodes:
        kind, evidence = route(node)
        status = kind
        if kind == 'boundary':
            if not set(evidence) <= set(native['boundaries'].get('passed_cases', [])):
                status = 'unresolved'
        elif kind in ('native', 'difference'):
            suite, *checks = evidence
            assert set(checks) <= set(assertions(suite)), evidence
            for mode in MODES:
                run = suites.get((mode, suite), {})
                lines = {line.strip() for line in run.get('output', '').splitlines()}
                if not run.get('ok') or not all('[OK] ' + check in lines for check in checks):
                    status = 'unresolved'
        elif kind == 'shared':
            evidence = {mode: probes[mode].get(node) for mode in MODES}
            if not all(row and row[0] and row[1] == 'passed' for row in evidence.values()):
                status = 'unresolved'
        records[node] = [status, evidence]
    for probe in probes.values():
        assert not probe.keys() - records.keys()
    totals = Counter(row[0] for row in records.values())
    report = {'totals': totals, 'nodes': records}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + '\n')
    saved = json.loads(args.output.read_text())
    assert list(saved['nodes']) == nodes
    assert Counter(row[0] for row in saved['nodes'].values()) == saved['totals']
    print(saved['totals'])
    return int(bool(totals['unresolved']) or not native['ok'])


if __name__ == '__main__':
    raise SystemExit(main())
