# Apple Screen Sharing — manual test plan

Run against the Mac mini (Tailscale host `100.83.17.80`). These cover what unit tests can't: a
real RFB server, Apple Diffie-Hellman auth, framebuffer rendering and live input. Moonlight is a
separate backend; its behaviour should be unchanged by any of this.

## Setup on the Mac (once)

1. System Settings ▸ General ▸ Sharing ▸ turn on **Screen Sharing**.
2. Note a macOS **account name** (short name) and its **password**.
3. Confirm Tailscale is running on the Mac and the iPhone.

## Setup in Foldside

1. Add (or edit) the computer with host `100.83.17.80`.
2. Set **Protocol → Screen Sharing**.
3. Enter the account name and password under **Screen Sharing**. Save.

## Cases

| # | Scenario | Steps | Expected |
|---|---|---|---|
| 1 | **My user on the console** | Be logged in and at the desktop on the Mac. Connect. | The desktop appears. Pointer moves, left/right/middle click, scroll, drag, pinch-zoom and the on-screen keyboard all work. ⌘ (Win key) acts as Command, Alt as Option — try ⌘Space (Spotlight) and ⌘Tab. |
| 2 | **Another user on the console** | On the Mac, fast-user-switch to a *different* account so it sits on that user's desktop (or its login). Connect with the first account's credentials. | Foldside shows and controls whatever is on the physical console — unlike Moonlight, input reaches it. (Note: this shares the console; it does not open a private virtual session — see README.) |
| 3 | **Login window** | Log the Mac fully out so it sits at the macOS login window. Connect. | The login window appears and is controllable; you can type a password and log in. |
| 4 | **Wrong password** | Edit the computer, change the password to something wrong, save. Connect. | A clear "Screen Sharing rejected the account name or password" card. No crash, no hang. Fix the password and reconnect successfully. |
| 5 | **Screen Sharing turned off** | Turn Screen Sharing off on the Mac. Connect. | A clear "Screen Sharing isn't answering… turn it on in System Settings ▸ General ▸ Sharing" card within a couple of seconds (not a long hang). |
| 6 | **Reconnect** | While connected, toggle the iPhone between Wi-Fi and cellular, or background and foreground the app. | The session drops and rejoins on its own (or shows the reconnect/again card), same as Moonlight. |
| 7 | **Resize** | While connected, change the Mac's display resolution. | The framebuffer resizes and the picture refits without disconnecting. |
| 8 | **Credentials storage** | After saving, confirm the password is never shown in the connection list, the connection log (Details), or anywhere but the Keychain. | Password appears nowhere outside the Keychain. |

## Known gaps to confirm (not bugs)

- No audio over Screen Sharing.
- No "log in as yourself" separate virtual session (Apple-only, undocumented); case 2 shares the
  console instead.
- A Mac configured only for the legacy VNC password (no account) shows an unsupported-security
  error — use an account name and password.
