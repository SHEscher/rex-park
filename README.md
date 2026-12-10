# rex-park

Park idle [Rex](https://www.superlogical.com/rex) sessions and bring them back later.

Parking saves a session's tabs, splits, pane folders and agent resume commands to
`~/.local/share/rex/parked/<name>.json`, then closes the session, so it no longer shows up in the session
menu. Unparking rebuilds the session and resumes each agent in its pane (for example
`claude --resume <id>` or `pi --session <id>`).

## Requirements

Written and tested with Rex 1.0.1 (server and CLI, API revision 31) and the Rex 1.0.0 macOS app.

## Install

Copy `park.lua` next to your `init.lua` (usually `~/.config/rex/`) and add:

```lua
require("park")
rex.bind("alt+cmd+p", "park")
rex.bind("alt+cmd+o", "unpark")
```

Then run `rex config reload`.

## Use

- `alt+cmd+p`: pick the sessions to park, check the summary, confirm.
- `alt+cmd+o`: pick a parked session to reopen.
- The same actions are in the command palette ("Park Sessions…", "Unpark Session…").
- "List Parked Sessions" and "List Open Sessions" in the palette show view-only lists (Enter closes
  them).

From the CLI:

```sh
rex do park session=NAME              # dry run: shows what would be saved
rex do park session=NAME yes=true     # park it
rex do unpark name=NAME
rex do parked --json                  # list parked sessions
rex do open_sessions --json           # list open sessions with their agents
```

## Notes

- Agents resume from the resume records Rex keeps for each pane. Claude Code needs the hook from
  `rex skill setup`; pi reports itself from version 1.6.1. Without a record, `claude --continue` or
  `pi --continue` is used as a fallback.
- Sessions with an agent that is working or waiting for input are skipped. Pass `force=true` to park
  them anyway.
- Screen contents are not kept, and floating panes are not saved.
- After unparking, the saved file is moved to `parked/.archive/` instead of being deleted.

## License

[MIT](LICENSE)
