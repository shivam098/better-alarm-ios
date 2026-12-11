# Wake Up Kid — an alarm you cannot ignore

An iOS alarm app built around one idea: **pressing Stop should not be enough.**
The alarm is only truly over once you have proved you are awake by completing a
mission — solving maths, retyping a phrase, shaking the phone, walking, doing
squats, or photographing a place in your home that you have to get out of bed to
reach.

Every mission is free. There is no paywall on waking up.

> **Validation.** Run the core suite with `swift test` in `AlarmyCore`.
> CI also builds the app against the iOS SDK and runs coordinator regression
> tests on a simulator (`WakeUpKid` scheme) without signing. A green simulator run does not verify
> real AlarmKit delivery, audio routing, permissions, camera or motion hardware.
> Those still require an iPhone and the device checklist below.

---

## Table of contents

- [Why this app is architected the way it is](#why-this-app-is-architected-the-way-it-is)
- [Requirements](#requirements)
- [Getting started on a Mac](#getting-started-on-a-mac)
- [Running the tests (do this first)](#running-the-tests-do-this-first)
- [Building and running the app](#building-and-running-the-app)
- [AlarmKit permission](#alarmkit-permission)
- [First build: what to expect](#first-build-what-to-expect)
- [Release builds (TestFlight)](#release-builds-testflight)
- [Repository layout](#repository-layout)
- [The missions](#the-missions)
- [Testing on a real device](#testing-on-a-real-device)
- [Privacy](#privacy)
- [Documentation](#documentation)
- [Licence](#licence)

---

## Why this app is architected the way it is

There is one platform fact that shapes everything else in this repository:

**AlarmKit always draws a Stop button on the system alarm alert, and a
third-party app cannot remove it, rename it, or make it conditional.**

That single constraint kills the naive design. If the only thing keeping you
awake is a mission screen inside the app, the user simply hits Stop on the
system alert, never launches the app, and goes back to sleep. Worse, iOS gives
no guaranteed background execution after that Stop, so the app cannot react and
re-arm itself.

The answer is **Mission Guard**:

> When an alarm is created, Wake Up Kid does not schedule one system alarm. It
> schedules a *chain* — the alarm itself, plus a series of follow-up system
> alarms at +1, +3, +6, +10, +15 minutes and beyond. Pressing Stop dismisses
> only the alert in front of you; the rest of the chain is untouched and the
> next one fires a minute later. **Completing a mission is the only thing that
> cancels the chain.**

Pre-scheduling is not an optimisation, it is the whole trick. The chain has to
exist on the system's timers *before* the user is asleep, because afterwards the
app may never get to run again.

Everything else follows from this:

| Decision | Reason |
| --- | --- |
| `AlarmyCore` has no Apple-framework imports | So the rules that make the alarm trustworthy can be tested in seconds on any machine, with no simulator and no signing. |
| Only one file imports AlarmKit | AlarmKit is new and its signatures are still moving. All the drift risk is quarantined in `AlarmKitScheduler.swift`. |
| The state machine is a pure reducer | Given a state and an event it returns a new state and a list of effects. It cannot accidentally forget to cancel a chain, because the tests enumerate every transition. |
| System alarm IDs are derived, not random | The ID is a hash of the occurrence key, so re-scheduling the same occurrence after a reboot replaces it instead of duplicating it. |
| Watchdog alarms cannot be snoozed | Snoozing a watchdog would reopen exactly the loophole the watchdog exists to close. |

The five invariants the test suite enforces:

1. Pressing Stop is **not** completing the alarm.
2. Failing a mission never dismisses the alarm.
3. Only mission completion cancels the watchdog chain.
4. Backgrounding the app mid-mission preserves progress; it does not reward you.
5. An incoming call can never cause a missed alarm.

---

## Requirements

| | |
| --- | --- |
| **macOS** | Sequoia 15 or later (Tahoe 26 recommended) |
| **Xcode** | **26.0 or later** — AlarmKit does not exist in earlier SDKs |
| **Device** | A physical iPhone running **iOS 26.0 or later** |
| **Apple Developer account** | Required for device and TestFlight builds — the App Group needs one |
| **XcodeGen** | `brew install xcodegen` — the `.xcodeproj` is generated, not committed |

> **The simulator is not enough.** AlarmKit alarms, Live Activities, Core Motion
> and the camera missions all need real hardware. You can run the app in the
> simulator to look at the UI, but you cannot test an alarm there.

---

## Getting started on a Mac

```bash
# 1. Clone
git clone https://github.com/shivam098/better-alarm-ios.git
cd better-alarm-ios

# 2. Install the project generator
brew install xcodegen

# 3. Verify the logic before you build anything
make test

# 4. Generate the Xcode project and open it
make open
```

`make open` runs `xcodegen generate` and then opens `WakeUpKid.xcodeproj`. The
project file is intentionally **not** committed — `project.yml` is the source of
truth, which keeps diffs readable and avoids the merge conflicts that
`project.pbxproj` is famous for.

---

## Running the tests (do this first)

```bash
make test
# equivalently:
cd AlarmyCore && swift test
```

This is the most useful command in the repository and the one you should run
before anything else. It needs **no Xcode project, no device, no simulator and
no signing** — `AlarmyCore` is a plain Swift package.

The suite includes backward-compatible decoding, saved combination/custom
typing configuration, snooze rounds and the independent wake-check deadline.
Coordinator integration tests run through the `WakeUpKid` Xcode scheme on iOS:

```bash
make project
xcodebuild test -project WakeUpKid.xcodeproj -scheme WakeUpKid \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' CODE_SIGNING_ALLOWED=NO
```

They cover permission prompts, Lock Screen Stop from a cold launch, the week of
repeating alarms planned ahead, one-time alarms that must not come back the next
day, time-zone changes, overlapping reconciliation and how firings are handed
to AlarmKit.

What it verifies:

| Test file | What it proves |
| --- | --- |
| `AlarmScheduleCalculatorTests` | Next-occurrence maths, repeat days, skip-next, and that a 02:30 alarm still fires correctly on the day the clocks change. |
| `AlarmStateMachineTests` | All five invariants above, plus snooze limits and interruption handling. |
| `MissionGuardTests` | The watchdog chain is planned correctly, survives Stop, and is cancelled by — and only by — mission completion. |
| `OverlapAndMissedWindowTests` | Two alarms landing on the same minute, and what counts as "missed" versus "still ringing". |
| `MissionGeneratorTests` | Every generator is reproducible from a seed, respects difficulty, never emits an unsolvable challenge, and does not repeat recent challenges. |
| `AntiCheatTests` | Shaking detection rejects mechanical/periodic motion; step counting rejects pre-banked steps; squat counting rejects partial reps and bouncing. |
| `StatisticsTests` | Streaks, grace days, and wake-time aggregates. |

Core tests check the rules; coordinator tests check scheduling and persistence.
Neither substitutes for a signed, physical-device alarm test.

---

## Building and running the app

Once `make test` is green:

1. **Team.** `project.yml` sets `DEVELOPMENT_TEAM: Y28582Q6WH` with automatic
   signing. To build under another team, change it there (or in Xcode's
   *Signing & Capabilities* tab after generating).

2. **Identifiers.** Wake Up Kid owns these identifiers:

   | Target | Identifier |
   | --- | --- |
   | App | `dev.wakeupkid.app` |
   | Widget extension | `dev.wakeupkid.app.widget` |
   | App Group | `group.dev.wakeupkid.app` |

   The App Group string appears in `Alarmy/Resources/WakeUpKid.entitlements`,
   `AlarmyWidget/WakeUpKidWidget.entitlements` and
   `Alarmy/Persistence/AlarmStore.swift`. All three must match, or the store
   silently falls back to a container the extension cannot read.

3. **App IDs and the App Group** are registered by Xcode's automatic signing
   (`-allowProvisioningUpdates` on the command line) the first time you build
   for a device or archive. They can also be created by hand under
   Certificates, Identifiers & Profiles.

4. **Regenerate and build:**

   ```bash
   make project
   open WakeUpKid.xcodeproj
   ```

   Select the `WakeUpKid` scheme, choose your connected iPhone, and run.

Source folders keep their original names (`Alarmy/`, `AlarmyWidget/`,
`AlarmyCore/`, `AlarmyTests/`); the targets, scheme, product and everything a
user or Apple sees are Wake Up Kid.

---

## AlarmKit permission

AlarmKit needs no entitlement and no capability: there is no
`com.apple.developer.alarmkit` key, and adding one makes provisioning fail. It
needs two things:

1. **`NSAlarmKitUsageDescription` in `Info.plist`.** Without it, or with an empty
   string, AlarmKit refuses to schedule anything.
2. **The person's permission, requested at runtime.** Wake Up Kid asks the first
   time someone saves an alarm that should ring, explains a refusal, and
   re-reads the permission every time it plans alarms, so turning it on later in
   Settings takes effect the next time the app is opened. The Reliability Check
   in Settings offers the same request and a link to Settings.

Also note `NSSupportsAlarmInterruptions` in `Info.plist`. That is the key that
stops a phone call silently swallowing your alarm — without it, an incoming call
at 06:59 can mean you never hear 07:00.

### What Wake Up Kid deliberately does *not* use

**Critical Alerts.** It is the obvious tool for "an alert that ignores Silent
Mode", and Apple routinely refuses it for alarm apps — it is reserved for
medical and public-safety alerts. Designing around an entitlement you will not
be granted is how alarm apps ship broken. AlarmKit provides the same
break-through behaviour through a supported route, so Wake Up Kid uses that and
treats Critical Alerts as a non-goal.

---

## First build: what to expect

Be clear about what has and has not been proven, so you know where to look if
something goes wrong.

Consult the CI run for your exact revision for core and iOS SDK results.
Local Windows checks cannot type-check SwiftUI or AlarmKit.
Unsigned simulator validation does not establish signed-device delivery.
When preparing a device build, check:

1. **`Alarmy/Scheduling/AlarmKitScheduler.swift`** — the only file that imports
   AlarmKit, and therefore the only place API drift can bite.
   `AlarmPresentation.Alert`'s initialiser changed between iOS 26.0 and 26.1;
   the `makeAlert` function carries a comment marking the exact line to adjust.
   If the build breaks, look here first.
2. **Strict-concurrency warnings.** `project.yml` deliberately sets
   `SWIFT_VERSION: "5.0"`, so actor-isolation and `Sendable` complaints arrive
   as warnings rather than errors. Do not switch to Swift 6 language mode until
   the app builds and runs; you will be fixing two problems at once.
3. **Sound resources.** Seven original synthesized WAV files are bundled.
   See [the sound notes](Alarmy/Resources/Sounds/README.md) for regeneration
   and platform limits.

Whatever turns up, the fix should be local. Platform APIs are deliberately kept
at the edges of the architecture so that a compiler surprise cannot force a
redesign.

---

## Release builds (TestFlight)

Version 1.0, build 1 (`MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in
`project.yml`). The store build carries:

- The App Group entitlement on both the app and the widget extension.
- `PrivacyInfo.xcprivacy` in both bundles: no tracking, no collected data, and
  the required-reason APIs the code uses — `UserDefaults` (CA92.1, plus 1C8F.1
  for the App Group suite) and system boot time (35F9.1, the monotonic mission
  clock in `AlarmyCore`).
- `ITSAppUsesNonExemptEncryption = NO`: the only cryptography is SHA-256 hashing
  of alarm identifiers.
- The owner's "Sunny Rooster" app icon as a single-size 1024 × 1024 `AppIcon`
  with Any (default), Dark and Tinted appearances.
- App Intent titles and descriptions that never mention "iPhone" (App Store
  Connect rejects that with ITMS-90626).

Archive and export an IPA without uploading it:

```bash
make project
xcodebuild -project WakeUpKid.xcodeproj -scheme WakeUpKid -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/WakeUpKid.xcarchive \
  -allowProvisioningUpdates archive
xcodebuild -exportArchive -archivePath build/WakeUpKid.xcarchive \
  -exportOptionsPlist ExportOptions.plist -exportPath build/export \
  -allowProvisioningUpdates
```

`ExportOptions.plist` (git-ignored) sets `method` to `app-store-connect`,
`destination` to `export`, `teamID` to `Y28582Q6WH` and `signingStyle` to
`automatic`. Upload the IPA with Xcode's Organizer or Transporter once an App
Store Connect record exists for `dev.wakeupkid.app`.

---

## Repository layout

```
better-alarm-ios/
├── AlarmyCore/                  Pure Swift package — no Apple frameworks
│   └── Sources/AlarmyCore/
│       ├── Models/              Alarm, MissionConfig, Weekday, AlarmOccurrence
│       ├── Scheduling/          Next-fire maths, Mission Guard, overlap rules
│       ├── State/               The alarm state machine and wake statistics
│       ├── Missions/            Challenge generators and anti-cheat validators
│       └── Support/             Clock abstraction, seeded RNG
│   └── Tests/                   7 test files — the real specification
│
├── Alarmy/                      The iOS app (product: WakeUpKid)
│   ├── App/                     Entry point, root view, scene-phase wiring
│   ├── Scheduling/              AlarmKit isolation, request building, coordinator
│   ├── Persistence/             App Group JSON store, challenge history
│   ├── Sensors/                 Permissions, motion, camera, interruptions
│   ├── Views/                   SwiftUI screens
│   └── Resources/               Info.plist, entitlements, privacy manifest, icon, sounds
│
├── AlarmyTests/                 Coordinator and AlarmKit-mapping tests (iOS simulator)
├── AlarmyWidget/                Live Activity for the ringing alarm
├── tools/                       Tone generator
├── docs/                        PRD and architecture notes
└── project.yml                  XcodeGen manifest — the project's source of truth
```

Two files are worth reading before the rest:

- **`AlarmyCore/Sources/AlarmyCore/State/AlarmStateMachine.swift`** — the rules
  of the product, expressed as a pure function.
- **`Alarmy/Views/MissionRunnerView.swift`** — the ringing screen. Its three
  omissions are the point: there is no dismiss button, no navigation away, and
  no way to reveal the answer.

---

## The missions

Photo and code targets can be registered in mission setup, including each
combination step. Only a Vision feature print or salted payload hash is saved.
Combination practice uses the saved steps, targets, repetitions and difficulty.
Typing missions support per-alarm custom sentences (one per line). Missing
targets and unavailable sensors offer a working, sensor-free backup mission.

Snooze limits and shortening survive relaunch and history clearing. Choose
"Complete mission to snooze" before solving to earn a snooze instead of
dismissing the alarm; ordinary mission completion still dismisses it.

### Post-dismissal wake check and sound controls

"Check I'm still awake" is opt-in and separate from Mission Guard. On mission
completion, the app persists a snapshot and schedules both a check alarm and a
later re-alarm before cancelling the mission chain. Confirm "I'm awake" in the
app during the response window to cancel the re-alarm. System Stop is not a
confirmation. Pending checks survive relaunch and history clearing; deleting
the alarm cancels its pending checks. As with all iOS alarms, system Stop
cannot be removed, and no unlimited background execution is promised.

Choose a backup tone for guard/re-alarm delivery. Spoken label/time, ramp
duration, app volume and vibration apply to the in-app mission, not to the
system alarm UI, whose volume/vibration/routing iOS controls.

Overnight sleep/snore recording, AI object hunt, speech/rhythm missions, habits,
custom backgrounds and sleep analysis are **not implemented**. They are separate
product work, not repaired existing flows. Recording would require an explicit
privacy/product decision before adding microphone access. Last-minute edit
protection is also not implemented; editing remains unrestricted.

All ten missions are free, with five difficulty levels and mission-specific
repetition ranges. Slide-to-stop is available without a mission.

| Mission | Type | Needs |
| --- | --- | --- |
| Maths | Mental | — |
| Missing symbol | Mental | — |
| Memory sequence | Mental | — |
| Typing | Mental | — |
| Shake | Physical | Motion sensors |
| Steps | Physical | Motion & Fitness permission |
| Squats | Physical | Camera |
| Photo | Physical | Camera |
| Barcode | Physical | Camera |
| Combination | Mixed | Depends on the saved steps |

The mission picker shows each mission's difficulty and the permissions it needs
*before* you select it, so nobody discovers at 06:00 that their chosen mission
needs a camera permission they denied.

**Anti-cheat is layered, not a single check:**

- *Steps* baseline on the first reading, so steps banked before the alarm do not
  count; the rate and the cadence are then cross-checked against each other.
- *Shake* requires a genuine direction reversal, a refractory period between
  counted shakes, and corroborating rotation — and rejects motion whose timing
  is too regular to be human.
- *Squats* require full range of motion and reject bouncing.

---

## Testing on a real device

Testing an alarm app is inherently awkward. Some practical advice:

- Set an alarm two minutes out, lock the phone, and put it face down. Do not
  keep the app in the foreground — that is not the case that matters.
- **Test the Stop button deliberately.** Press Stop and go back to sleep. If
  the app works, another alarm arrives about a minute later. That is Mission
  Guard, and it is the single most important behaviour to confirm.
- **Test with the app force-quit.** Swipe it away from the app switcher, then
  wait for the alarm. It must still ring: the alarms live on the system's
  timers, not in your process.
- **Test with Silent Mode on and a Focus active.** Both should be broken
  through.
- **Test an incoming call.** Have someone call you a minute before the alarm.
  The alarm must still arrive.
- **Reboot the phone** with an alarm pending, and confirm it still fires.
- **Change the time zone** with the app force-quit (Settings → General → Date &
  Time, turn off *Set Automatically*). The next alarm must still ring at its
  local time, and opening the app shows one notice about the change.
- **Leave a repeating alarm alone for a few days.** Stop it only from the Lock
  Screen and never open the app; it must ring on every repeat day.
- **Stop a one-time alarm without its mission** and let the guard run out. It
  must not ring again the next day, and the list shows it switched off.
- **Test the post-dismissal check separately.** Enable it, complete a mission,
  then force-quit the app. Stop the check alarm without confirming in-app and
  verify the already-scheduled re-alarm arrives. Repeat and confirm "I'm awake"
  within the response window; the re-alarm should be cancelled.
- Watch the logs with Console.app or:

  ```bash
  xcrun devicectl device info details    # find your device
  log stream --predicate 'subsystem == "dev.wakeupkid.app"' --level debug
  ```

The Settings → Reliability screen inside the app lists anything that could stop
an alarm working — a missing permission, Low Power Mode, a denied notification
setting — in plain language.

---

## Privacy

Wake Up Kid has no account, no server, and no analytics.

- Alarms, history and statistics live in the App Group container on the device.
- Camera frames for the squat and photo missions are processed **on device** and
  are never written to disk or transmitted. The photo mission stores a
  perceptual hash of your reference photo, not the photo itself.
- Motion data is read only while a mission is running.

---

## Documentation

| Document | Contents |
| --- | --- |
| [`docs/PRD.md`](docs/PRD.md) | The full product requirements document: goals, personas, all 11 missions, a 35-row edge-case matrix, the data model, and traceability back to the original SRS. |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | How the layers fit together, why the seams are where they are, and the sequence of an alarm firing. |

If you only read one thing, read §6.2 of the PRD — the Mission Guard rationale.
It explains why this app is built the way it is rather than the obvious way.

---

## Licence

MIT. See [LICENSE](LICENSE).
