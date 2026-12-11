# ChatDesk

A file explorer, an editor and an agent chat side by side, as an overlay for the Omarchy desktop shell. The agent
works on **one file only**: the one open in the editor.

General coding agents load a lot you did not ask for: global instructions, project files, skills, web access. For
editing a single document I wanted the opposite, so ChatDesk runs the agent in a sealed setup and hands it just the
file and the request.

## Features
- Overlay opened from a bar button: folder tree, editor and chat tabs; previous chats can be reopened.
- File operations from the tree: new folder, rename, trash (recoverable), copy, open with the default app.
- The chat runs `opencode` with:
  - a private config folder and an empty workspace, so no global instructions or `AGENTS.md` are loaded;
  - skills off, shell and web fetch denied, file tools allowed only for the target file;
  - on raw models, the bundled system prompt stripped, so the request holds only the agent's own short prompt, the
    environment block and the message.
- Answers stream into the chat as they arrive.

## Tech
QML (Quickshell, Omarchy shell plugin API), Bash (`chatdesk-chat`, the agent runner), Python (`chatdesk-fs`, a
filesystem helper that prints one JSON object per command).

## Install
Copy the folder into the Omarchy shell's plugin folder and enable **ChatDesk** (overlay and bar widget). Needs
`opencode` with a configured model.


## Licence
MIT, see `LICENSE`.

By [David Grubešić](https://github.com/DavidGrubesic).
