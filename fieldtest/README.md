# Fieldmart field test (Flutter)

A test store app that loads the SDK the way a real app does, an autopilot inside it that plays a scripted
journey, and harnesses that measure it from outside. It is not part of the published package (`.pubignore`).

| Folder | What it is |
|---|---|
| `fieldmart_ui/` | The app: screens, data client, autopilot, frame probe and the `Telemetry` seam. No SDK dependency. |
| `app_off/` | The app without the SDK (variants `off`, `off2`). |
| `app_sdk/` | The app with the SDK from this repository (variants `core`, `buffer`, `stream-img`, `stream-noimg`). |
| `harness/` | `fmh.py` (Linux desktop on a private X display), `android.py` (adb: an emulator or a phone), `ci-android.sh` and `ci-linux.sh` (the emulator and the Linux desktop jobs of `.github/workflows/fieldtest.yml`). |
| `shared/` | A vendored copy of the field test's shared files: the journey, ids, labels, the fixture generator and the gateway. Do not edit; it is replaced as a whole. |

The app reads its launch settings from `FM_*` environment variables on Linux and from `fm*` intent string
extras on Android (`FM_RUN`/`fmRun`, `FM_VARIANT`/`fmVariant`, `FM_SCENARIO`/`fmScenario`, `FM_BASE_URL`/`fmBaseUrl`,
`FM_FIXTURES`/`fmFixtures`, `FM_TOKEN`/`fmToken`, `FM_EVIDENCE`/`fmEvidence`, `FM_AUTOPILOT`/`fmAutopilot`, ...).
With the SDK on, `fmBaseUrl` is the Traceway server, e.g. `https://cloud.tracewayapp.com`.
`FM_SESSION_IDLE_MS`/`fmSessionIdleMs` sets the SDK's session inactivity timeout (15 minutes otherwise), and
`FM_SESSIONS=0`/`fmSessions=0` starts the SDK with `sessions: false`.

For live tests with a local project, set `FM_TOKEN` to that project's test token before running
`fmh.py` or `android.py`. The default is `flutter-dev-token`. Both runners keep that default in
`--capture` mode even when `FM_TOKEN` is set. Use a disposable project. Keep the original gateway
ledger private, including copies made with `shared/gateway/ledger.mjs export`. Even `--no-bodies`
keeps request headers. The Flutter harnesses strip authorization before writing run results.

The remote-rule journey (`S7i`) needs a live gateway. Create the stream rule in
`shared/session-rule.json` in the test project, target it to the run's `fm.run`, and launch
with `--run-id` set to that value and `--scenario S7i --variant buffer`. Delete the test
rule afterward. Both runners enable remote settings for this journey and check that
the gateway accepted an OpAMP request and a recording. Capture mode cannot serve the rule.

Tests: `flutter test` in `fieldmart_ui/` checks the tick generator against the shared reference ticks, the UI
texts against `shared/labels.json`, and that every id of `shared/ids.json` is on its screen.

Both runners check every applicable journey step and checkpoint against `shared/journey.json`.
Steps can finish out of order. Missing or repeated markers invalidate the run even when the app
reports success. Check `problems` in `run.json` and the markers in `app.log` before rerunning it.
An invalid measured run makes the command exit with a nonzero status. Blocks and plans finish the
remaining variants and keep all results. Linux blocks use the final attempt after the usual retry.

**Process restarts during a journey.** In `S7b` the diagnostic reports an unhandled error and exits. In
`S7e` the harness kills the app. Both runners wait until the scheduled relaunch, then start a new process
with the same app data and pass the original start time in `FM_RESUME_TIME` or `fmResumeTime`.
The driver continues from the relaunch step. The run is invalid if the app stays in the same process,
restarts early, skips a step or repeats one. Check `journeyPids` in `run.json` and the times in `driver.log`.
These two functional tests omit measurements that require a single process. Run
`python3 -m unittest discover -s fieldtest/harness -p test_harness.py` from the repository root to
check the launch and restart logic offline.

The workflow is started by hand (`gh workflow run fieldtest.yml -f mode=build|smoke|plan -f targets=both|android|linux ...`)
and uses no secrets. It has two jobs: `android-emulator` (an API 34 emulator, `ci-android.sh`) and `linux-xvfb` (the
Linux desktop build on Xvfb with Mesa's software renderer, `ci-linux.sh`, the same `fmh.py` as on a workstation, with
`--tools fieldtest/shared`, `--capture` and platform `flutter-linux@ci`; plan mode with scenario `S0` runs its startup
procedure, every variant from a cold process, 10 times). On each runner the gateway runs in capture
mode and the captured requests come back as the workflow artifact (`fieldtest-flutter-android-<run>`,
`fieldtest-flutter-linux-<run>`): `out/ledger/` is the gateway's ledger, `out/<campaign>/<platform>/` the run
folders. They are forwarded into a Traceway instance and checked afterwards with the field test's shared tools
(`gateway.mjs forward --ledger out/ledger --run <run id> --speed 1`, `ledger.mjs export`, `tw/check.mjs`).

**After the kill.** A phone ends an app by killing it in the background, so a session's own end happens on the next
launch, once the session has expired. The evidence runs show it with `--expire-and-relaunch S` (both harnesses; the
workflow's `relaunch` input, 45 s by default): the SDK variants start with a session inactivity timeout of S seconds,
and S + 5 s after the journey's end (Home, 5 s, stopped) the harness launches the app once more, without the
autopilot and with `fmSessions=0`, for 10 s, then Home, 5 s, stopped. That launch sends the killed session's
`session.end` and `app.memory.peak` and reports no new session. The SDK still assigns a separate ID to any
signals from this second launch. Its output is `app-relaunch.log` in the run folder, its times are `relaunch`
in `run.json`, and its requests are part of the run's ledger. Both harnesses invalidate a run if this
launch fails, never becomes ready, reuses the expired session ID, or misses the background step.
Check the original session in Traceway to confirm delivery of `session.end`.
S must be longer than the journey's longest
pause between two inputs while the app runs (S6 has 29 s from its last tap to the stop).
