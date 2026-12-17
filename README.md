## Emergent ED
To be honest, I really don't know why, but by some reasons I decided to make my own ed's implementation. I've added arrow keys control and shell commands support, if you wanna use it you can download emergent compiler from https://github.com/3plz/Emergent.

It's just a project for fun, no more.

In command mode, use the up and down arrow keys to browse the last 100 non-empty commands. The unfinished command is restored when you return to the newest entry. History lasts for the current session.

## Differences from the original ed

Use `5C` to edit line 5 in an interactive terminal. The existing text appears with the cursor at the end; edit it and press Enter to apply the change. `u` undoes the edit. The `c` command still replaces lines with newly entered text. `C` edits one line at a time.
