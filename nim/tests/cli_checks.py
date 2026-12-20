"""Black-box checks for the actual built and relocated native CLI."""

import os
import select
import signal
import subprocess

import pytest


def execute(binary, args, cwd, source=None):
    return subprocess.run([str(binary), *map(str, args)], cwd=cwd,
                          input=source, text=True, capture_output=True,
                          timeout=10)


def test_plain_file_runs_from_outside_checkout(slip, tmp_path):
    script = tmp_path / 'program.slip'
    script.write_text(
        "print 'hello'; total: 0; for {i} 0 4 [total: + i]; total",
    )
    result = execute(slip, [script], tmp_path)
    assert result.returncode == 0, result.stderr
    assert result.stdout == 'hello\n6\n'
    assert result.stderr == ''


def test_stdin_program_uses_normal_execution(slip, tmp_path):
    result = execute(slip, ['-'], tmp_path, "x: 40\nx + 2\n")
    assert result.returncode == 0, result.stderr
    assert result.stdout == '42\n' and result.stderr == ''


def test_values_are_displayed_without_forced_json(slip, tmp_path):
    result = execute(slip, ['-'], tmp_path, "'Ada'")
    assert result.returncode == 0, result.stderr
    assert result.stdout == 'Ada\n'


def test_no_arguments_start_a_persistent_repl(slip, tmp_path):
    result = execute(slip, [], tmp_path,
                     "x: 40\nf: fn {n} [n + x]\nf 2\nx: 10\nf 2\nexit\n")
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ['40', '<function>', '42', '10', '12']
    assert result.stderr == ''


def test_repl_errors_recover_and_effects_are_not_repeated(slip, tmp_path):
    result = execute(slip, [], tmp_path,
                     "print 'once'\n1 / 0\n(\n40 + 2\nexit\n")
    assert result.returncode == 0
    assert result.stdout == 'once\n42\n'
    assert result.stderr.count('slip:') == 2
    assert result.stderr.count('Division by zero') == 1


def test_repl_eof_exits_cleanly(slip, tmp_path):
    result = execute(slip, [], tmp_path, '')
    assert result.returncode == 0
    assert result.stdout == result.stderr == ''


def test_file_errors_retain_prior_effects_and_report_once(slip, tmp_path):
    script = tmp_path / 'broken.slip'
    script.write_text("print 'before'; stderr 'note'; 1 / 0")
    result = execute(slip, [script], tmp_path)
    assert result.returncode == 1
    assert result.stdout == 'before\n'
    assert result.stderr.startswith('note\nslip: ')
    assert result.stderr.count('Division by zero') == 1


def test_missing_file_is_a_clear_error(slip, tmp_path):
    result = execute(slip, [tmp_path / 'missing.slip'], tmp_path)
    assert result.returncode == 1
    assert result.stdout == '' and 'missing.slip' in result.stderr
    assert result.stderr.count('slip:') == 1


def test_callable_results_are_data(slip, tmp_path):
    result = execute(slip, ['-'], tmp_path,
                     "make: fn {} [fn {} [print 'unexpected'; 7]]; (make)")
    assert result.returncode == 0, result.stderr
    assert result.stdout == '<function>\n' and result.stderr == ''


def test_help_and_invalid_arguments(slip, tmp_path):
    help_result = execute(slip, ['--help'], tmp_path)
    assert help_result.returncode == 0 and 'usage: slip' in help_result.stdout
    assert '--root' not in help_result.stdout
    assert '--eval' not in help_result.stdout
    for args in [['--eval'], ['--root'], ['one.slip', 'two.slip']]:
        result = execute(slip, args, tmp_path)
        assert result.returncode == 2 and 'usage: slip' in result.stderr


@pytest.mark.skipif(os.name != 'posix', reason='POSIX signal check')
def test_repl_interrupt_exits_cleanly(slip, tmp_path):
    process = subprocess.Popen(
        [str(slip)], cwd=tmp_path, stdin=subprocess.PIPE,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        process.stdin.write("print 'ready'\n")
        process.stdin.flush()
        ready, _, _ = select.select([process.stdout], [], [], 10)
        assert ready and process.stdout.readline() == 'ready\n'
        process.send_signal(signal.SIGINT)
        out, err = process.communicate(timeout=5)
        assert process.returncode == 130
        assert out == err == ''
    finally:
        if process.poll() is None:
            process.kill()
            process.communicate()


@pytest.mark.skipif(os.name != 'posix', reason='POSIX terminal check')
def test_interactive_repl_has_a_prompt(slip, tmp_path):
    import pty

    master, slave = pty.openpty()
    try:
        with subprocess.Popen([str(slip)], cwd=tmp_path, stdin=slave,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as process:
            os.write(master, b'exit\n')
            out, err = process.communicate(timeout=10)
            assert process.returncode == 0
            assert 'SLIP REPL' in out and '>> ' in out
            assert err == ''
    finally:
        os.close(master)
        os.close(slave)
