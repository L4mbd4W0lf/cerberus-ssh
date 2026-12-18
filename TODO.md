# To do

Features that are wanted but not started. Nothing here is promised for a release.

## UI tests that fail

The file tab sometimes does not open: on 13 December 2026, one run of `FilesTests` failed `testAFolderIsCopiedWithEverythingInIt` and `testATypedPathIsGoneTo`, both with "the file tab did not open". The next run passed every test, with nothing changed in between.

- [ ] Find out why the file tab sometimes does not open in a UI test (the step that waits for it, or the app being slow to show it), and make it reliable.

`SidebarTests.testNavigatorIconsDimWhenTheAppIsInactive` fails every time, on `main` as well (13 December 2026): the icon's contrast with the app inactive is 0.253 against a limit of 0.203 (80% of 0.253 when active), so it measures no dimming at all. It reads pixels off the screen after bringing Finder to the front.

- [x] Find out whether the icons no longer dim (a change in how the glass bar draws when inactive) or the test no longer sees it (what is on screen behind the window), and fix whichever it is. (The test: the screenshot's image now reports its size in pixels, so the test's scale came out as 1 on a Retina screen and it sampled a patch near the window's corner, the same before and after. The icons do dim. The scale now comes from the screen.)

The live tests (18 December 2026): every one that waited for a host to say connected (or failed) in the sidebar timed out, from `LiveSessionTests` and `LiveHostKeyTests`, though the sessions connected. Since the sidebar became an outline view (2 December) the row's state is in its accessibility label ("live-1, connected") and its value is the name alone; the tests read the value. Fixed in `connectedRow` and a new `statusRow`, which every such check now uses. All live tests pass but `LiveTwoFactorTests`, which skip themselves without Docker and were not run.

## Automatic backups that run while the app is closed

Today automatic backups only run while the app is open: `startAutoBackupSchedule()` (`CerberusSSH/Backup/AutoBackup.swift`) checks every quarter of an hour, and if the folder is missing (a network share or external drive not connected) the backup fails and is retried later. Make it a launch agent that `launchd` runs whether the app is open or not, and when the folder is not there, keep the backup in Application Support and move it across once the folder comes back.

Decided: the agent runs the app's own executable in a headless mode, not a separate helper. The vault data key and the backup passphrase are device-only items in the legacy login keychain (`DataKeyStore.swift`, `ExportPassphraseStore.swift` in the kit), trusted by the signature of the program that made them; a separate helper would get a Keychain prompt on every run, and only the Sync build has an access group to share. The same executable has the same signature, so no prompt and no new target.

The agent:

- [x] `Contents/Library/LaunchAgents/com.cerberusssh.backup.plist` in the bundle, with `BundleProgram` `Contents/MacOS/CerberusSSH` and argument `--background-backup`, `StartInterval` (900 seconds) and `StartOnMount` (so it runs when a share or drive comes back). (Named `com.mythicalsoft.CerberusSSH.backup.plist`, after the bundle id; also `RunAtLoad`, so a backup that came due while the Mac was off is caught up at login. Source in `CerberusSSH/LaunchAgents/`, copied by the target's Copy Launch Agent phase and kept out of Resources.)
- [x] Register it with `SMAppService.agent(plistName:)` when automatic backups are turned on, unregister when they are turned off. Handle `requiresApproval` (it shows in System Settings ▸ General ▸ Login Items & Extensions) and say so in Settings ▸ Backup, with a button to open that pane. (`BackgroundBackupAgent`; also checked at every launch. Never in the UI-test build.)
- [x] A custom `main()` that checks for `--background-backup` before SwiftUI starts and runs one backup with no window, Dock icon or `NSApplication`, then exits. (`CerberusSSHMain` and `BackgroundBackupMode`; the backup itself is `AutoBackupRun` in the kit, which the app's own runs use too. It never prepares the vault, so it makes no data key. Exits 0, or 1 when the backup failed. Not run in the UI-test build.)
- [x] Read the settings from the app's defaults domain by suite name (bundle id), since `launchd` does not start it as the app. (Not by suite name: `UserDefaults(suiteName:)` refuses the app's own bundle id. The program runs from inside the bundle, so `.standard` is the app's domain; checked by running it.)
- [x] Remove the in-app 15-minute loop; "Back Up Now" stays in the app. (Not removed: it makes the backups only while the agent is not allowed to run, waiting for approval or unavailable, so backups never stop for want of a click in System Settings. With the agent on, the loop only notes what the agent did.)

Sharing the store with the open app:

- [x] A read-only way to open the catalogue in the kit (next to `localContainer`): no migration, no `adoptLegacyStore`, no `StoreBackups` copies or pending restore. If the stored version is not exactly the current one, skip the run and record why. (`ReadOnlyCatalogue`: SQLite's online backup through a read-only connection into a private temporary folder, so it is one consistent moment even while the app writes; waits up to 15 seconds while the catalogue is busy. `OpenError.notCurrent` says why a run was skipped.)
- [x] The background run writes nothing to the store. `appSettings.lastExportAt` is taken from `autoBackupLastAt` the next time the app opens. (`noteBackgroundBackups`, at every check.)
- [x] A lock file (`flock`) in Application Support so the app's "Back Up Now" and the agent never write a backup at the same time. (`BackupLock`, `backup.lock`; never waits, and the app's own runs already take it.)

When the folder is not there (done for the in-app schedule: `PendingBackups` in the kit; the agent will use the same):

- [x] Write the backup to `~/Library/Application Support/CerberusSSH/PendingBackups/` and count it as taken, so the schedule moves on.
- [x] Keep only the newest pending one (each backup is a whole snapshot).
- [x] On every run, if the folder is back: copy the pending one across, check it (size, and that it opens), remove the local copy, then remove the oldest in the folder beyond the number to keep.
- [x] Settings ▸ Backup shows "1 backup waiting for the folder" rather than the error, with the folder it is waiting for.
- [x] Cloud folders (`~/Library/CloudStorage`, iCloud Drive) are nearly always present and upload on their own, so this mostly matters for shares and drives; nothing special for them.

Checks:

- [ ] The no-local-execution check still passes (a `launchd` agent is not the terminal running a local process, but run it).
- [ ] `AutoBackupTests` drive the in-app schedule today; give UI tests a way to trigger the headless run (or keep an in-app trigger for tests only).
- [x] Unit tests for the pending-backup move and retention, including the folder coming back mid-move. (`PendingBackupsTests` in the kit.)
- [ ] README and release notes: the background item, where pending backups are kept, and that they include secrets sealed with the backup passphrase.
- [ ] Needs a commit in each repository (read-only store opener in the kit); note the pairing.

## Upgrade the port forwarding UI

The windows and sheets for port forwarding, and how forwards are presented, need a design pass. Scope not decided yet.

- Where it lives now: `CerberusSSH/Forwards/ForwardViews.swift`, `CerberusSSH/Forwards/SidebarForwards.swift`, the forwards part of `CerberusSSH/Hosts/HostEditorView.swift`, and the model in `CerberusSSH/App/AppModel/AppModel+Forwards.swift`.
- [ ] Review the current sheets and sidebar list, and decide what to change.
- [ ] Redesign the add / edit sheets.
- [ ] Improve how forwards and their state are shown (sidebar, host inspector, session status bar).

## Import hosts from iTerm2 profiles

Today the only thing brought in from iTerm2 is a colour preset (`.itermcolors`, via `ITermColors.theme(from:name:)` in the kit, from Settings ▸ Appearance ▸ Your themes ▸ Import from iTerm2…). Hosts come only from `~/.ssh/config` (`SSHConfigImporter`).

Where iTerm2 keeps profiles:

- `~/Library/Preferences/com.googlecode.iterm2.plist` (or the custom folder set under "Load preferences from a custom folder"): profiles under `New Bookmarks`, colour presets under `Custom Color Presets`.
- `~/Library/Application Support/iTerm2/DynamicProfiles/`: JSON with the same profile keys. The easiest place to start.

What to do:

- [ ] Read profiles from both places and offer the ones whose command is `ssh …` as hosts. iTerm2 has no host field, so parse the command (user, host, `-p`, `-i`, `-J`, `-o` options) and skip the ones that cannot be read.
- [ ] Carry over the profile's name and tags (as a group?).
- [ ] Bring the profile's colours in as a custom theme and set it on the host.
- [ ] Maybe: font and size, cursor style, scrollback.
- [ ] Import the presets saved in iTerm2 itself (`Custom Color Presets`), not only exported `.itermcolors` files.

Gaps in today's `.itermcolors` import, to fix while here:

- [x] The `(Dark)` / `(Light)` variants newer iTerm2 writes are ignored; only the plain keys are read. (A preset with separate colours now imports as two themes.)
- [x] "Calibrated" colours are read as sRGB, so they come out slightly off. (Calibrated and P3 are now converted to sRGB.)
- [ ] Bold, cursor text and link colours are dropped.

## Import hosts from other apps

People moving from another client should be able to bring their hosts. Paths and formats below are from memory and need checking against a real install before building each one. Passwords that the other app encrypts with its own scheme are not imported; the host comes in without one.

### Tabby

- `~/Library/Application Support/tabby/config.yaml` (YAML).
- [ ] Profiles with `type: ssh`: host, port, user, key paths, jump host, group, colour scheme.
- Passwords are in the Keychain or Tabby's encrypted vault: skip them.

### SecureCRT

- `~/Library/Application Support/VanDyke/SecureCRT/Config/Sessions/**/*.ini`, one file per session; folders are groups.
- [ ] Hostname, port, username, key file, port forwards, colours.
- Passwords are encrypted with SecureCRT's own scheme: skip them.

### Royal TSX

- Documents are `.rtsx` (XML, can be encrypted with a document password); the app can also export to CSV.
- [ ] Start with the CSV export; read `.rtsx` directly later if it is worth it.
- [ ] Folders as groups, SSH connections as hosts, credentials only where they are not encrypted.

### FileZilla

- `~/.config/filezilla/sitemanager.xml` (XML).
- [ ] SFTP sites as hosts (skip plain FTP), folders as groups, user, port, key file.
- Passwords are only base64-encoded, so they can be read: bring them into the vault, and say so in the import sheet.

### Cyberduck / Mountain Duck

- One `.duck` bookmark per host (property list), in Cyberduck's application support folder.
- [ ] SFTP bookmarks as hosts: host, port, user, key file, default remote folder.
- Passwords are in the Keychain under Cyberduck's entries: skip them.

### Shared

- [ ] One step that parses an `ssh …` command line into a host (user, host, `-p`, `-i`, `-J`, `-o`), used by the iTerm2 profile import above (and Shuttle, if it is ever added).
- [ ] One import sheet for all of these, like `ImportSSHConfigSheet`: pick the source, preview the hosts, choose which to bring in, and report what was skipped and why.

## Saved workspaces

A saved set of hosts that opens together with a double-click: as one tab of panes or as a tab each, in the current window or a new one. Listed in a sidebar tab of its own, and made either from scratch or from a tab that is already open.

The name is Workspace for the user. In the code it needs a name of its own (`SavedWorkspace`), because "workspace" there already means the main window and its tabs (`WorkspaceTab`, `CerberusSSH/Workspace/`, "workspace windows").

Where things are now: the sidebar tabs are `SidebarTab` (`CerberusSSH/Workspace/SidebarTabs.swift`); hosts are opened by `AppModel.connect(to:placement:)` with a `SessionPlacement` (`.newTab`, `.splitRight`…, `.newWindow`); a tab's arrangement is its `PaneLayout`; the tab's context menu is in `CerberusSSH/Workspace/TabBar.swift`; snippets are the `Snippet` model.

The model:

- [x] A `SavedWorkspace` SwiftData model in the kit: name, an ordered list of hosts (by host id, so renaming or moving a host keeps it), how it opens, and the options below. CloudKit-safe (everything optional or defaulted), with the schema version bumped and `SchemaFreezeTests` updated, as `SchemaFreeze.swift` says. (Schema 1.7.0. The split layout is a `SavedPaneLayout`, its panes positions in the host list, so one host can have two panes.)
- [x] How it opens, one choice that is the double-click default: Current Window + Tabs, Current Window + Panes, New Window + Tabs, New Window + Panes. (`WorkspaceOpening`; opened by `AppModel.open(_:as:openWindow:)`. New Window is a terminal window, as a tab pulled out is.)
- [x] When a host is already connected: open a new session (the default) or reuse the session that is open. A setting on each workspace. (`reusesOpenSessions`: such a host is left out of what opens, and its session stays where it is.)
- [x] A host that has since been deleted is skipped when opening, and shown as missing in the editor. (Skipped when opening, and said so once.)
- [x] Include workspaces in backups and restore (`CerberusVault/Backup`).

The sidebar tab:

- [x] A Workspaces tab in `SidebarTab`, listing them by name with their host count (and the group colours of their hosts, as a tab shows them).
- [x] Double-click opens it the workspace's own way. Return does the same, as for hosts.
- [x] Context menu: Open, then Open As ▸ each of the other three ways, for this time only (the workspace's setting is unchanged); Edit…, Duplicate, Rename, Delete (asks first).
- [x] A + button and an empty state that says how to make one (from the button, or from a tab's context menu).

Making and editing one:

- [x] An editor sheet: name, the hosts (add from a host picker, remove, drag to reorder), how it opens, and what to do with hosts that are already connected.
- [x] Tab context menu: Save as Workspace… opens the editor filled in from the tab: its hosts in pane order, Panes (or Tabs for a single-pane tab), and its split layout.
- [ ] Maybe: Save Window as Workspace…, from every terminal tab in the window, opened as Tabs.

Extras:

- [x] Keep the split layout: saved from a tab, a workspace keeps how its panes are split (sides and divider positions, the tab's `PaneLayout` with host ids in place of session ids), and opening it as Panes rebuilds that layout. Without one (or after hosts were added or removed in the editor), Panes splits evenly. (Panes are kept by position in the host list rather than host id, so one host can have two.)
- [x] Command on open: each host in a workspace can have a command or a snippet that is sent once it has connected (e.g. `cd` to a folder, `tail -f` a log). Sent once, after the shell is ready, never on a reconnect. (`PaneStartup`, by position; a snippet's blanks are left at their defaults.)
- [x] Broadcast on open: a workspace opened as Panes can start with broadcast on, every pane ticked.
- [ ] Open from Quick Connect: workspaces show in Quick Connect (⌘K) beside hosts, and in a menu (Session ▸ Open Workspace ▸ …), and a workspace can have its own keyboard shortcut. (Quick Connect, found by name once something is typed, and Session ▸ Open Workspace are done; shortcuts of its own are not.)

Checks:

- [x] Unit tests in the kit for the model (an ordered host list, deleted hosts skipped, the saved layout mapped back from host ids to new sessions) and the schema snapshot.
- [ ] UI tests: open each of the four ways, Open As from the context menu, Save as Workspace from a split tab and reopen it with the same layout, a command on open running in the right pane. (`WorkspacesTests` covers all but New Window + Panes and the reopened split's shape (only its pane count). `LiveWorkspaceOpenTests` checks commands on open and broadcast against the test server; it needs the private tooling's `sshd` to run.)
- [ ] Help: a section on workspaces; the shortcut catalogue if they get shortcuts. (A Workspaces tip is in Help ▸ Tips; the catalogue waits on shortcuts, if they are added.)

## Replace SwiftTerm with libghostty for the terminal

Render the terminal with libghostty, the terminal engine behind the Ghostty terminal, in place of SwiftTerm. Nothing has been looked into yet: start with a spike that answers the questions below, and only then decide whether to swap.

Where things are now: SwiftTerm is pinned exactly in the kit (`Package.swift`, 1.99.0) and used only in `CerberusTerminal` (`TerminalSessionView.swift`, `TerminalAppearance.swift`, `TerminalContextMenu.swift`, `LogReplayView.swift`, `TerminalUITestSupport.swift`). Bytes come from the SSH channel through `TerminalTransport` (`CerberusSSHCore/TerminalTransport.swift`), so a swap stays inside `CerberusTerminal`.

Find out first:

- [ ] What libghostty offers today: its API, licence, how stable it is, and how it is built (Zig) and linked into a Swift package and a signed, notarised app.
- [ ] That it can be fed bytes from our own SSH channel and send keystrokes back, with no local process or pty. The app must never start a local process.
- [ ] What it would give: speed, rendering quality (Metal), correctness of escape sequences, ligatures (SwiftTerm cannot join them), and accessibility (VoiceOver reading the screen).
- [ ] What it would cost: build complexity, app size, and release risk.

The spike:

- [ ] A live session rendered by libghostty next to SwiftTerm, behind a debug switch, to compare by eye and with the performance gate.

What would have to be rebuilt on it, if the answer is yes:

- [ ] Themes (`TerminalAppearance`, including following the app's light or dark), font, size and cursor style.
- [ ] Selection, copy (and copy on select), the paste confirmation for multi-line text and control characters, and OSC 52 clipboard writes (off by default).
- [ ] Scrollback, Find in the terminal, ⌘-click links, and the context menu.
- [ ] Broadcast input to several panes, split panes, and moving a pane to another tab or window with its screen.
- [ ] Session recordings and log replay (`LogReplayView`).
- [ ] The UI tests' hooks into the terminal (`TerminalUITestSupport`).
- [ ] `THIRD_PARTY_NOTICES.md` and the README: remove SwiftTerm, add libghostty and anything it brings in.

Not decided: whether to replace SwiftTerm at all depends on what the spike finds.
