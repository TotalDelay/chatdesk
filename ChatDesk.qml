import QtQuick
import QtQuick.Controls as QQC
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Ui

Item {
  id: root

  property var shell: null
  property var manifest: null
  property bool opened: false

  property color background: Color.menu.background
  property color foreground: Color.menu.text
  property color border: Color.menu.border
  property color accent: Color.accent
  property color urgent: Color.urgent
  property color dim: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.56)
  property color faint: Qt.rgba(foreground.r, foreground.g, foreground.b, 0.12)

  readonly property string chatScript: Qt.resolvedUrl("chatdesk-chat").toString().replace(/^file:\/\//, "")
  readonly property string fsScript: Qt.resolvedUrl("chatdesk-fs").toString().replace(/^file:\/\//, "")

  readonly property int cardWidth: Math.min(Style.space(1140), panel.width - Style.gapsOut * 2)
  readonly property int cardHeight: Math.min(Style.space(720), panel.height - Style.gapsOut * 2)
  readonly property int headerHeight: Style.space(60)
  readonly property int explorerWidth: Math.min(Style.space(400), cardWidth * 0.4)

  // ------------------------------------------------------------------ chat
  // The right pane shows one main view at a time; the message bar at the
  // bottom stays alive in every view so the agent is always one keystroke
  // away, even mid-edit.
  property string mainView: "chat"   // "chat" | "editor" | "sessions" | "min"
  property string chatError: ""
  property var partRows: ({})
  property string savedSessionId: ""
  property bool unreadReply: false
  // The conversation belongs to a file, not to the window: this is the path
  // whose transcript chatModel is holding right now. It trails the active tab
  // except while a run is in flight, when it stays with the file that run
  // started on so the reply lands in the right place.
  property string chatTabPath: ""

  // Only the -raw models: on anything else opencode 1.18.30 drops the agent
  // prompt and the claude-max plugin pastes its own over the top, which is
  // exactly the outside context this chat exists to avoid.
  readonly property var modelOptions: [
    { value: "anthropic-sdk/claude-opus-5-raw", label: "Opus 5" },
    { value: "anthropic-sdk/claude-fable-5-1-raw", label: "Fable 5.1" },
    { value: "anthropic-sdk/claude-opus-4-8-raw", label: "Opus 4.8" },
    { value: "anthropic-sdk/claude-sonnet-5-raw", label: "Sonnet 5" },
    { value: "anthropic-sdk/claude-sonnet-4-6-raw", label: "Sonnet 4.6" }
  ]
  property string modelId: "anthropic-sdk/claude-opus-5-raw"

  // Stop / prompt-editing state.
  property bool stoppedByUser: false
  property string lastPrompt: ""

  // -------------------------------------------------------------- sessions
  property var sessionRows: []
  property string sessionsError: ""

  // ---------------------------------------------------------------- editor
  // One buffer per tab; the single TextArea always holds the active tab and
  // buffers swap in and out on tab switch.
  property var editorTabs: []        // { path, buffer, dirty, loaded }
  property int activeTab: -1
  property bool activeDirty: false
  property bool editorLoading: false
  property bool editorGuard: false   // suppresses dirty-marking on programmatic set
  property string editorLoadPath: ""
  property string pendingLoadPath: ""
  property string editorError: ""
  property bool renamingTab: false
  property var pendingPathRename: null   // { oldPath, newPath }
  readonly property var currentTab: activeTab >= 0 && activeTab < editorTabs.length
    ? editorTabs[activeTab] : null
  readonly property bool anyTabDirty: {
    if (activeDirty) return true
    for (var i = 0; i < editorTabs.length; i++)
      if (i !== activeTab && editorTabs[i].dirty) return true
    return false
  }

  // -------------------------------------------------------------- explorer
  // A persistent root folder with an inline expandable tree below it.
  property string fsPath: Quickshell.env("HOME")
  property string fsParent: ""
  property var fsRows: []
  property var expandedPaths: ({})
  property int hiddenAtRoot: 0
  property bool showHidden: false
  property string fsError: ""
  property bool fsLoadedOnce: false
  property string entryAction: ""        // "" | "mkdir" | "rename"
  property string entryActionTarget: "" // full path being renamed
  property string confirmDeletePath: ""
  // Clipboard survives across folders so a file can be copied into more
  // than one destination without re-copying it each time.
  property string clipboardPath: ""
  property string clipboardName: ""

  // --------------------------------------------------------- pinned folders
  property var pinnedFolders: []   // array of path strings
  property string hoveredPin: ""   // path or hint shown beside the strip
  readonly property string pinsFilePath:
    (Quickshell.env("XDG_STATE_HOME") || Quickshell.env("HOME") + "/.local/state")
      + "/chatdesk/pins.json"

  // --------------------------------------------------- floating pick menus
  property bool modelMenuOpen: false

  function open(payloadJson) {
    opened = true
    chatError = ""
    if (!fsLoadedOnce) refreshTree()
    // Summoned with a target, e.g. from the opencode file tray:
    //   omarchy-shell shell summon admin.chatdesk '{"file":"/path/to/notes.md"}'
    var payload = ({})
    try { payload = JSON.parse(payloadJson || "{}") || ({}) } catch (error) { payload = ({}) }
    if (payload.file) openPath(String(payload.file))
    else if (payload.folder) revealFolder(String(payload.folder))
    Qt.callLater(function() { inputField.forceActiveFocus() })
  }

  // Root the explorer at `folder` and pin it, so the place a file came from
  // stays one click away for the rest of the session.
  function revealFolder(folder) {
    if (!folder) return
    setRoot(folder)
    pinFolder(folder)
  }

  // Open one file the way the explorer would: root + pin its folder, then
  // text into an editor tab, anything else out to its desktop handler.
  function openPath(path) {
    if (!path) return
    var cut = String(path).lastIndexOf("/")
    revealFolder(cut > 0 ? path.substring(0, cut) : "/")
    activateEntry({ path: path, dir: false })
  }

  function close() {
    opened = false
    cancelEntryAction()
  }

  function dismiss() {
    close()
    if (shell && typeof shell.hide === "function")
      shell.hide((manifest && manifest.id) || "admin.chatdesk")
  }

  // ------------------------------------------------------------------ chat

  function sendMessage() {
    var message = inputField.text.trim()
    if (!message || chatProcess.running) return
    var tab = currentTab
    if (!tab) {
      chatError = "Open a file first — the agent writes into the file you have open."
      return
    }
    // The agent is handed the file from disk, so what is on disk has to be
    // what you are looking at.
    if (activeDirty) saveEditor()
    inputField.clear()
    chatError = ""
    partRows = {}
    lastPrompt = message
    stoppedByUser = false
    chatModel.append({ role: "user", body: message })
    chatModel.append({ role: "status", body: "thinking…" })
    chatList.positionViewAtEnd()
    chatProcess.command = [chatScript, "send", modelId, tab.path,
      tab.session || "new", message]
    chatProcess.running = true
  }

  // ---- one conversation per open file ----------------------------------
  // chatModel only ever holds the transcript of `chatTabPath`; the others
  // sit in their tab until swapped back in.

  function storeChatRows() {
    var tab = tabForPath(chatTabPath)
    if (!tab) return
    var rows = []
    for (var i = 0; i < chatModel.count; i++) {
      var row = chatModel.get(i)
      if (row.role !== "status") rows.push({ role: row.role, body: row.body })
    }
    tab.chat = rows
  }

  function tabForPath(path) {
    if (!path) return null
    for (var i = 0; i < editorTabs.length; i++)
      if (editorTabs[i].path === path) return editorTabs[i]
    return null
  }

  // Swap the visible transcript over to `path`. Refused mid-run: the reply
  // still belongs to the file the run started on.
  function syncChatToTab(path) {
    if (chatProcess.running || path === chatTabPath) return
    storeChatRows()
    chatTabPath = path || ""
    chatModel.clear()
    partRows = {}
    savedSessionId = ""
    var tab = tabForPath(chatTabPath)
    if (tab) {
      savedSessionId = tab.session || ""
      var rows = tab.chat || []
      for (var i = 0; i < rows.length; i++) chatModel.append(rows[i])
      Qt.callLater(function() { chatList.positionViewAtEnd() })
    }
    unreadReply = false
  }

  // Kills the opencode process outright. chatdesk-chat exec's opencode, so
  // the process the shell owns *is* opencode — no orphan keeps working.
  function stopAgent() {
    if (!chatProcess.running) return
    stoppedByUser = true
    chatProcess.running = false
  }

  // Puts a prompt back in the input so it can be corrected and resent.
  function editPrompt(text) {
    inputField.text = String(text || "")
    mainView = "chat"
    inputField.forceActiveFocus()
    inputField.selectAll()
  }

  // Agents are read as seen from the current root, so a project's
  // .opencode/agents show up whenever ChatDesk is rooted in that project.
  // Forget the conversation about this file and start over on it.
  function newChat() {
    if (chatProcess.running) chatProcess.running = false
    chatModel.clear()
    partRows = {}
    chatError = ""
    savedSessionId = ""
    unreadReply = false
    mainView = "chat"
    var tab = tabForPath(chatTabPath)
    if (tab) {
      tab.session = ""
      tab.chat = []
    }
    inputField.forceActiveFocus()
  }

  function toggleChatExpanded() {
    if (mainView === "chat") {
      mainView = editorTabs.length > 0 ? "editor" : "min"
    } else {
      mainView = "chat"
      unreadReply = false
      Qt.callLater(function() { chatList.positionViewAtEnd() })
    }
  }

  function clearStatusRows() {
    for (var i = chatModel.count - 1; i >= 0; i--)
      if (chatModel.get(i).role === "status") chatModel.remove(i)
  }

  function setStatus(text) {
    for (var i = chatModel.count - 1; i >= 0; i--) {
      if (chatModel.get(i).role === "status") {
        chatModel.setProperty(i, "body", text)
        return
      }
    }
    chatModel.append({ role: "status", body: text })
    chatList.positionViewAtEnd()
  }

  function handleChatLine(line) {
    var event
    try { event = JSON.parse(line) } catch (error) { return }

    if (event.sessionID && String(event.sessionID) !== savedSessionId) {
      savedSessionId = String(event.sessionID)
      // Pin it to the file so follow-ups ("shorter", "undo that") continue
      // the same conversation even after switching tabs and back.
      var tab = tabForPath(chatTabPath)
      if (tab) tab.session = savedSessionId
    }

    if (event.type === "text" && event.part) {
      var id = String(event.part.id || "")
      var text = String(event.part.text || "")
      if (partRows[id] !== undefined) {
        chatModel.setProperty(partRows[id], "body", text)
      } else {
        clearStatusRows()
        partRows[id] = chatModel.count
        chatModel.append({ role: "assistant", body: text })
      }
      if (mainView === "chat") chatList.positionViewAtEnd()
      else unreadReply = true
    } else if (event.type === "tool" && event.part && event.part.tool) {
      setStatus("using " + String(event.part.tool) + "…")
    } else if (event.type === "step_start") {
      setStatus("thinking…")
    } else if (event.type === "error") {
      clearStatusRows()
      // opencode nests the real text under error.data.message; the flat
      // `message` only exists on errors this script emits itself.
      var detail = event.error && event.error.data && event.error.data.message
        ? String(event.error.data.message) : ""
      var name = event.error && event.error.name ? String(event.error.name) : ""
      chatError = detail || String(event.message || "")
        || (name ? name : "The agent could not be reached")
    }
  }

  // -------------------------------------------------------------- sessions

  function showSessions() {
    if (mainView === "sessions") {
      mainView = "chat"
      return
    }
    mainView = "sessions"
    sessionsError = ""
    if (sessionsProcess.running) return
    sessionsProcess.output = ""
    sessionsProcess.command = [chatScript, "sessions"]
    sessionsProcess.running = true
  }

  // Reopening an old chat attaches it to the file you have open now, which
  // is the only file anything you send next can touch.
  function openSession(id, title) {
    if (chatProcess.running) chatProcess.running = false
    var tab = currentTab
    if (!tab) {
      sessionsError = "Open a file first — a chat always belongs to one file."
      return
    }
    chatTabPath = tab.path
    savedSessionId = String(id)
    tab.session = savedSessionId
    chatModel.clear()
    partRows = {}
    chatError = ""
    unreadReply = false
    mainView = "chat"
    chatModel.append({ role: "status", body: "loading chat…" })
    historyProcess.output = ""
    historyProcess.command = [chatScript, "history", String(id)]
    historyProcess.running = true
    inputField.forceActiveFocus()
  }

  function cleanTitle(title) {
    return String(title || "").replace(/[*`#]/g, "").trim() || "Untitled chat"
  }

  function relTime(ms) {
    var seconds = (Date.now() - Number(ms)) / 1000
    if (seconds < 90) return "just now"
    if (seconds < 3600) return Math.round(seconds / 60) + " min ago"
    if (seconds < 86400) return Math.round(seconds / 3600) + " h ago"
    return Math.round(seconds / 86400) + " d ago"
  }

  // ---------------------------------------------------------------- editor

  function guardSet(text) {
    editorGuard = true
    editorArea.text = text
    editorGuard = false
  }

  function storeActiveBuffer() {
    var tab = currentTab
    if (!tab) return
    tab.buffer = editorArea.text
    tab.dirty = activeDirty
  }

  function requestLoad(path) {
    pendingLoadPath = path
    editorLoading = true
    if (editorLoadPath === path) editorFile.reload()
    else editorLoadPath = path
  }

  function openEditor(path) {
    for (var i = 0; i < editorTabs.length; i++) {
      if (editorTabs[i].path === path) {
        switchTab(i)
        mainView = "editor"
        return
      }
    }
    storeActiveBuffer()
    var tabs = editorTabs.slice()
    tabs.push({ path: path, buffer: "", dirty: false, loaded: false,
                session: "", chat: [] })
    editorTabs = tabs
    activeTab = tabs.length - 1
    activeDirty = false
    editorError = ""
    renamingTab = false
    guardSet("")
    requestLoad(path)
    syncChatToTab(path)
    mainView = "editor"
  }

  function switchTab(index) {
    if (index === activeTab || index < 0 || index >= editorTabs.length) {
      mainView = "editor"
      return
    }
    storeActiveBuffer()
    syncChatToTab(editorTabs[index].path)
    activeTab = index
    renamingTab = false
    editorError = ""
    var tab = editorTabs[index]
    if (tab.loaded) {
      guardSet(tab.buffer)
      activeDirty = tab.dirty
      editorLoading = false
      pendingLoadPath = ""
      editorLoadPath = tab.path
    } else {
      guardSet("")
      activeDirty = false
      requestLoad(tab.path)
    }
    mainView = "editor"
  }

  function closeTab(index) {
    if (index < 0 || index >= editorTabs.length) return
    var tabs = editorTabs.slice()
    tabs.splice(index, 1)
    var nextActive = activeTab
    if (index < activeTab) nextActive = activeTab - 1
    else if (index === activeTab) nextActive = Math.min(index, tabs.length - 1)
    editorTabs = tabs
    activeTab = -1   // force switchTab to apply the buffer
    renamingTab = false
    if (tabs.length === 0) {
      guardSet("")
      activeDirty = false
      editorLoading = false
      pendingLoadPath = ""
      editorLoadPath = ""
      syncChatToTab("")
      mainView = "chat"
      inputField.forceActiveFocus()
      return
    }
    switchTab(nextActive)
  }

  function saveEditor() {
    var tab = currentTab
    if (!tab) return
    editorError = ""
    tab.buffer = editorArea.text
    editorFile.setText(editorArea.text)
    tab.dirty = false
    activeDirty = false
    editorTabs = editorTabs.slice()
  }

  function renameActiveTab(newName) {
    var tab = currentTab
    renamingTab = false
    var value = String(newName || "").trim()
    if (!tab || !value || value === fileName(tab.path)) return
    var parent = tab.path.slice(0, tab.path.lastIndexOf("/"))
    pendingPathRename = { oldPath: tab.path, newPath: parent + "/" + value }
    runFsAction(["rename", tab.path, value])
  }

  // A rename moves everything living under that path. Rewriting the state
  // that referenced it — root, pins, expanded folders, open tabs — is what
  // keeps the rest of the UI (agents included) reading the right place.
  function rewriteUnder(path, oldPath, newPath) {
    if (path === oldPath) return newPath
    if (path.indexOf(oldPath + "/") === 0) return newPath + path.slice(oldPath.length)
    return path
  }

  function applyPathRename(oldPath, newPath) {
    fsPath = rewriteUnder(fsPath, oldPath, newPath)

    var pins = pinnedFolders.slice()
    var pinsChanged = false
    for (var i = 0; i < pins.length; i++) {
      var nextPin = rewriteUnder(pins[i], oldPath, newPath)
      if (nextPin !== pins[i]) { pins[i] = nextPin; pinsChanged = true }
    }
    if (pinsChanged) {
      pinnedFolders = pins
      savePins()
    }

    var expanded = ({})
    for (var key in expandedPaths)
      expanded[rewriteUnder(key, oldPath, newPath)] = true
    expandedPaths = expanded

    var tabs = editorTabs.slice()
    for (var t = 0; t < tabs.length; t++)
      tabs[t].path = rewriteUnder(tabs[t].path, oldPath, newPath)
    editorTabs = tabs
    chatTabPath = rewriteUnder(chatTabPath, oldPath, newPath)
    if (currentTab) editorLoadPath = currentTab.path
  }

  // -------------------------------------------------------------- explorer

  function refreshTree() {
    if (fsListProcess.running) return
    confirmDeletePath = ""
    fsListProcess.output = ""
    fsListProcess.command = [fsScript, "tree", fsPath,
      JSON.stringify(Object.keys(expandedPaths)), showHidden ? "1" : "0"]
    fsListProcess.running = true
  }

  function setRoot(path) {
    fsPath = path
    refreshTree()
  }

  function pinCurrentFolder() {
    pinFolder(fsPath)
  }

  function pinFolder(path) {
    if (!path || pinnedFolders.indexOf(path) >= 0) return
    pinnedFolders = pinnedFolders.concat([path])
    savePins()
  }

  function unpinFolder(index) {
    var folders = pinnedFolders.slice()
    folders.splice(index, 1)
    pinnedFolders = folders
    hoveredPin = ""
    savePins()
  }

  function savePins() {
    pinsFile.setText(JSON.stringify(pinnedFolders) + "\n")
  }

  function toggleExpand(row) {
    var next = ({})
    for (var key in expandedPaths) next[key] = true
    if (next[row.path]) delete next[row.path]
    else next[row.path] = true
    expandedPaths = next
    refreshTree()
  }

  function runFsAction(args) {
    if (fsActionProcess.running) return
    fsActionProcess.output = ""
    fsActionProcess.command = [fsScript].concat(args)
    fsActionProcess.running = true
  }

  function startNewFolder() {
    entryAction = "mkdir"
    entryActionTarget = ""
    actionField.text = ""
    actionField.forceActiveFocus()
  }

  function startRename(path) {
    entryAction = "rename"
    entryActionTarget = path
    actionField.text = fileName(path)
    actionField.forceActiveFocus()
    actionField.selectAll()
  }

  function cancelEntryAction() {
    entryAction = ""
    entryActionTarget = ""
  }

  function commitEntryAction() {
    var value = actionField.text.trim()
    if (!value) {
      cancelEntryAction()
      return
    }
    if (entryAction === "mkdir") {
      runFsAction(["mkdir", fsPath, value])
    } else if (entryAction === "rename") {
      var parent = entryActionTarget.slice(0, entryActionTarget.lastIndexOf("/"))
      pendingPathRename = { oldPath: entryActionTarget, newPath: parent + "/" + value }
      runFsAction(["rename", entryActionTarget, value])
    }
    cancelEntryAction()
    inputField.forceActiveFocus()
  }

  function copyEntry(path) {
    clipboardPath = path
    clipboardName = fileName(path)
  }

  function pasteClipboard() {
    if (!clipboardPath) return
    runFsAction(["copy", clipboardPath, fsPath])
  }

  function requestDelete(path) {
    if (confirmDeletePath === path) {
      confirmDeletePath = ""
      deleteResetTimer.stop()
      runFsAction(["trash", path])
      return
    }
    confirmDeletePath = path
    deleteResetTimer.restart()
  }

  function activateEntry(row) {
    if (row.dir) {
      toggleExpand(row)
      return
    }
    probeProcess.target = row.path
    probeProcess.output = ""
    probeProcess.command = [fsScript, "probe", row.path]
    probeProcess.running = true
  }

  function isTabPath(path) {
    for (var i = 0; i < editorTabs.length; i++)
      if (editorTabs[i].path === path) return true
    return false
  }

  function humanSize(bytes) {
    var value = Number(bytes || 0)
    if (value < 1024) return value + " B"
    var units = ["KB", "MB", "GB", "TB"]
    for (var i = 0; i < units.length; i++) {
      value /= 1024
      if (value < 1024 || i === units.length - 1)
        return (value >= 10 ? Math.round(value) : value.toFixed(1)) + " " + units[i]
    }
    return ""
  }

  function shortPath(path) {
    var home = Quickshell.env("HOME")
    return path.indexOf(home) === 0 ? "~" + path.slice(home.length) : path
  }

  function fileName(path) {
    var parts = String(path).split("/")
    return parts[parts.length - 1]
  }

  function ellipsize(text, limit) {
    var value = String(text || "")
    return value.length > limit ? value.slice(0, limit - 1) + "…" : value
  }

  ListModel { id: chatModel }

  FileView {
    id: pinsFile
    path: root.pinsFilePath
    watchChanges: false
    atomicWrites: true
    printErrors: false
    onLoaded: {
      try {
        var rows = JSON.parse(text() || "[]")
        if (Array.isArray(rows)) root.pinnedFolders = rows
      } catch (error) {
        root.pinnedFolders = []
      }
    }
  }

  FileView {
    id: editorFile
    path: root.editorLoadPath
    watchChanges: false
    atomicWrites: true
    printErrors: true
    onLoaded: {
      if (!root.pendingLoadPath || path !== root.pendingLoadPath) return
      var loadedPath = root.pendingLoadPath
      root.pendingLoadPath = ""
      root.editorLoading = false
      for (var i = 0; i < root.editorTabs.length; i++) {
        if (root.editorTabs[i].path !== loadedPath) continue
        root.editorTabs[i].buffer = text()
        root.editorTabs[i].loaded = true
        root.editorTabs[i].dirty = false
        if (i === root.activeTab) {
          root.guardSet(root.editorTabs[i].buffer)
          root.activeDirty = false
        }
        break
      }
    }
    onLoadFailed: {
      if (!root.pendingLoadPath) return
      root.pendingLoadPath = ""
      root.editorLoading = false
      root.editorError = "Could not read this file"
    }
    onSaveFailed: {
      root.activeDirty = true
      root.editorError = "Could not save this file"
    }
  }

  Process {
    id: chatProcess
    command: []
    stdout: SplitParser {
      onRead: function(segment) { root.handleChatLine(segment) }
    }
    onExited: function(exitCode) {
      root.clearStatusRows()
      if (root.stoppedByUser) {
        root.stoppedByUser = false
        chatModel.append({ role: "status", body: "stopped — edit the prompt below and send again" })
        chatList.positionViewAtEnd()
      } else if (exitCode !== 0 && !root.chatError) {
        root.chatError = "The agent could not be reached"
      }
      // The agent has just rewritten the file; pull it back into the tab so
      // what you are reading is what is on disk.
      if (root.opened) {
        root.refreshTree()
        for (var i = 0; i < root.editorTabs.length; i++)
          if (i !== root.activeTab && !root.editorTabs[i].dirty)
            root.editorTabs[i].loaded = false
        if (root.currentTab && !root.activeDirty)
          root.requestLoad(root.currentTab.path)
      }
      // Tabs switched mid-run kept the transcript pinned to the file the run
      // belonged to; now it can follow the tab again.
      if (root.currentTab && root.currentTab.path !== root.chatTabPath)
        root.syncChatToTab(root.currentTab.path)
    }
  }

  Process {
    id: sessionsProcess
    property string output: ""
    command: []
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: sessionsProcess.output = text
    }
    onExited: function(exitCode) {
      var rows = []
      try { rows = JSON.parse(sessionsProcess.output || "[]") } catch (error) { rows = [] }
      if (exitCode !== 0 || !Array.isArray(rows)) {
        root.sessionsError = "Previous chats could not be loaded"
        return
      }
      root.sessionRows = rows
      root.sessionsError = ""
    }
  }

  Process {
    id: historyProcess
    property string output: ""
    command: []
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: historyProcess.output = text
    }
    onExited: function(exitCode) {
      root.clearStatusRows()
      var result = ({})
      try { result = JSON.parse(historyProcess.output || "{}") } catch (error) { result = ({}) }
      if (result.ok !== true || !Array.isArray(result.messages)) {
        root.chatError = "That chat could not be loaded"
        return
      }
      for (var i = 0; i < result.messages.length; i++) {
        var message = result.messages[i]
        chatModel.append({
          role: message.role === "user" ? "user" : "assistant",
          body: String(message.text || "")
        })
      }
      chatList.positionViewAtEnd()
    }
  }

  Process {
    id: probeProcess
    property string target: ""
    property string output: ""
    command: []
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: probeProcess.output = text
    }
    onExited: function(exitCode) {
      var result = ({})
      try { result = JSON.parse(probeProcess.output || "{}") } catch (error) { result = ({}) }
      if (result.ok === true && result.text === true)
        root.openEditor(probeProcess.target)
      else
        root.runFsAction(["open", probeProcess.target])
    }
  }

  Process {
    id: fsListProcess
    property string output: ""
    command: []
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: fsListProcess.output = text
    }
    onExited: function(exitCode) {
      var result = ({})
      try { result = JSON.parse(fsListProcess.output || "{}") } catch (error) { result = ({}) }
      if (result.ok === true) {
        // Replacing the model resets the list's scroll; put it back so
        // expanding a deep folder doesn't fling the view to the top.
        var savedY = entryList.contentY
        root.fsPath = String(result.path)
        root.fsParent = String(result.parent || "")
        root.fsRows = Array.isArray(result.rows) ? result.rows : []
        root.hiddenAtRoot = Number(result.hiddenAtRoot || 0)
        root.fsError = ""
        root.fsLoadedOnce = true
        Qt.callLater(function() {
          var maxY = Math.max(0, entryList.contentHeight - entryList.height)
          entryList.contentY = Math.max(0, Math.min(savedY, maxY))
        })
      } else {
        root.fsError = String(result.error || "Folder could not be read")
      }
    }
  }

  Process {
    id: fsActionProcess
    property string output: ""
    command: []
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: fsActionProcess.output = text
    }
    onExited: function(exitCode) {
      var result = ({})
      try { result = JSON.parse(fsActionProcess.output || "{}") } catch (error) { result = ({}) }
      var ok = result.ok === true
      root.fsError = ok ? "" : String(result.error || "Action failed")
      if (root.pendingPathRename) {
        var rename = root.pendingPathRename
        root.pendingPathRename = null
        if (ok) root.applyPathRename(rename.oldPath, rename.newPath)
      }
      root.refreshTree()
    }
  }

  Timer {
    id: deleteResetTimer
    interval: 3000
    repeat: false
    onTriggered: root.confirmDeletePath = ""
  }

  PanelWindow {
    id: panel
    visible: root.opened
    // Reactively track the focused monitor by name (HyprlandMonitor.screen
    // is sometimes null) so the card always lands where the user is,
    // instead of sticking to whichever screen it first resolved to.
    screen: {
      var mon = Hyprland.focusedMonitor
      if (mon && mon.screen) return mon.screen
      var name = mon ? mon.name : ""
      for (var i = 0; i < Quickshell.screens.length; i++)
        if (Quickshell.screens[i].name === name) return Quickshell.screens[i]
      return Quickshell.screens.length > 0 ? Quickshell.screens[0] : null
    }
    anchors { top: true; bottom: true; left: true; right: true }
    mask: Region { item: card }
    color: "transparent"
    WlrLayershell.namespace: "chatdesk"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.opened && cardHover.hovered
      ? WlrKeyboardFocus.OnDemand : WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore

    BorderSurface {
      id: card
      width: root.cardWidth
      height: root.cardHeight
      anchors.centerIn: parent
      color: root.background
      borderSpec: Border.surfaceSpec("menu", "border", root.border, Math.max(1, Style.normalBorderWidth))
      radius: Style.cornerRadius

      HoverHandler { id: cardHover }

      Item {
        id: keyCatcher
        anchors.fill: parent
        focus: true
        z: 1

        Keys.priority: Keys.AfterItem
        Keys.onPressed: function(event) {
          if (event.key === Qt.Key_Escape) {
            if (root.modelMenuOpen) {
              root.modelMenuOpen = false
              event.accepted = true
              return
            }
            root.dismiss()
            event.accepted = true
          }
        }
        MouseArea {
          anchors.fill: parent
          z: -1
          onPressed: function(event) {
            root.modelMenuOpen = false
            event.accepted = false
          }
        }
      }

      // ------------------------------------------------------------ header
      Item {
        id: header
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        height: root.headerHeight
        z: 2

        // Title, then the pinned-folder strip. Hovering a pin writes its
        // path into the hint line beside the strip instead of raising a
        // tooltip, which keeps the header flat and quiet.
        Row {
          id: headerLeft
          anchors.left: parent.left
          anchors.leftMargin: Style.spacing.panelPadding
          anchors.right: sessionsButton.left
          anchors.rightMargin: Style.spacing.md
          anchors.verticalCenter: parent.verticalCenter
          spacing: Style.spacing.sm

          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: "CHATDESK"
            textFormat: Text.PlainText
            color: root.foreground
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.heading
            font.bold: true
          }

          Row {
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.spacing.xs

            Repeater {
              model: root.pinnedFolders

              delegate: Rectangle {
                id: pinSlot
                required property string modelData
                required property int index

                readonly property bool active: root.fsPath === modelData

                width: Style.space(30)
                height: Style.space(30)
                radius: Style.cornerRadius
                color: active
                  ? Style.selectedFillFor(root.foreground, root.accent)
                  : (pinHover.hovered
                    ? Style.hoverFillFor(root.foreground, root.accent) : "transparent")
                border.width: 1
                border.color: active ? root.accent : root.faint

                HoverHandler {
                  id: pinHover
                  onHoveredChanged: root.hoveredPin = hovered ? pinSlot.modelData : ""
                }

                Text {
                  anchors.centerIn: parent
                  text: "\uf07b"
                  textFormat: Text.PlainText
                  color: pinSlot.active ? root.accent : root.foreground
                  font.family: Style.font.menuFamily
                  font.pixelSize: Style.font.caption
                }

                // Unpin handle, revealed on hover so the strip stays clean.
                Rectangle {
                  anchors.right: parent.right
                  anchors.top: parent.top
                  anchors.margins: -Style.space(3)
                  width: Style.space(14)
                  height: Style.space(14)
                  radius: width / 2
                  visible: pinHover.hovered || unpinHover.hovered
                  color: unpinHover.hovered ? root.urgent : root.background
                  border.width: 1
                  border.color: unpinHover.hovered ? root.urgent : root.faint
                  z: 2

                  HoverHandler { id: unpinHover }

                  Text {
                    anchors.centerIn: parent
                    text: "\uf00d"
                    textFormat: Text.PlainText
                    color: unpinHover.hovered ? root.background : root.dim
                    font.family: Style.font.menuFamily
                    font.pixelSize: Math.round(Style.font.caption * 0.8)
                  }

                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.unpinFolder(pinSlot.index)
                  }
                }

                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.setRoot(pinSlot.modelData)
                }
              }
            }

            // The empty slot: a dashed drop-square that pins the current
            // root. A fresh install shows only this one.
            Item {
              id: addPinSlot
              width: Style.space(30)
              height: Style.space(30)

              readonly property bool alreadyPinned:
                root.pinnedFolders.indexOf(root.fsPath) >= 0
              readonly property color strokeColor: addPinHover.hovered
                ? root.accent : root.dim

              HoverHandler {
                id: addPinHover
                onHoveredChanged: root.hoveredPin = hovered
                  ? (addPinSlot.alreadyPinned
                    ? root.shortPath(root.fsPath) + " is already pinned"
                    : "pin " + root.shortPath(root.fsPath))
                  : ""
              }

              Canvas {
                id: addPinCanvas
                anchors.fill: parent
                opacity: addPinSlot.alreadyPinned ? 0.35 : 1

                Connections {
                  target: addPinSlot
                  function onStrokeColorChanged() { addPinCanvas.requestPaint() }
                }

                onPaint: {
                  var ctx = getContext("2d")
                  ctx.reset()
                  var r = Style.cornerRadius
                  var inset = 1.5
                  var w = width - inset * 2
                  var h = height - inset * 2
                  ctx.strokeStyle = addPinSlot.strokeColor
                  ctx.lineWidth = 1
                  ctx.setLineDash([3, 3])
                  ctx.beginPath()
                  ctx.moveTo(inset + r, inset)
                  ctx.lineTo(inset + w - r, inset)
                  ctx.quadraticCurveTo(inset + w, inset, inset + w, inset + r)
                  ctx.lineTo(inset + w, inset + h - r)
                  ctx.quadraticCurveTo(inset + w, inset + h, inset + w - r, inset + h)
                  ctx.lineTo(inset + r, inset + h)
                  ctx.quadraticCurveTo(inset, inset + h, inset, inset + h - r)
                  ctx.lineTo(inset, inset + r)
                  ctx.quadraticCurveTo(inset, inset, inset + r, inset)
                  ctx.closePath()
                  ctx.stroke()
                }
              }

              Text {
                anchors.centerIn: parent
                text: "\uf067"
                textFormat: Text.PlainText
                color: addPinSlot.strokeColor
                opacity: addPinSlot.alreadyPinned ? 0.35 : 1
                font.family: Style.font.menuFamily
                font.pixelSize: Style.font.caption
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: addPinSlot.alreadyPinned
                  ? Qt.ArrowCursor : Qt.PointingHandCursor
                onClicked: root.pinCurrentFolder()
              }
            }
          }

          Text {
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(0, headerLeft.width - x)
            text: root.hoveredPin
              ? (root.hoveredPin.indexOf("/") === 0
                ? root.shortPath(root.hoveredPin) : root.hoveredPin)
              : ""
            textFormat: Text.PlainText
            color: root.dim
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideLeft
          }
        }

        Button {
          id: sessionsButton
          anchors.right: newChatButton.left
          anchors.rightMargin: Style.spacing.xs
          anchors.verticalCenter: parent.verticalCenter
          iconText: "\uf1da"
          tooltipText: "Previous chats"
          selected: root.mainView === "sessions"
          focusable: true
          foreground: root.foreground
          accent: root.accent
          onClicked: root.showSessions()
        }

        Button {
          id: newChatButton
          anchors.right: closeButton.left
          anchors.rightMargin: Style.spacing.xs
          anchors.verticalCenter: parent.verticalCenter
          text: "New chat"
          tooltipText: "Forget this conversation and start over"
          focusable: true
          foreground: root.foreground
          accent: root.accent
          fontSize: Style.font.caption
          onClicked: root.newChat()
        }

        Button {
          id: closeButton
          anchors.right: parent.right
          anchors.rightMargin: Style.spacing.md
          anchors.verticalCenter: parent.verticalCenter
          iconText: "\uf00d"
          tooltipText: "Close (Esc)"
          focusable: true
          foreground: root.foreground
          accent: root.accent
          onClicked: root.dismiss()
        }

        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: 1
          color: root.faint
        }
      }

      // ---------------------------------------------------------- explorer
      Item {
        id: explorer
        width: root.explorerWidth
        anchors.left: parent.left
        anchors.top: header.bottom
        anchors.bottom: parent.bottom
        z: 2

        Item {
          id: explorerBar
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          height: Style.space(48)

          Button {
            id: upButton
            anchors.left: parent.left
            anchors.leftMargin: Style.spacing.sm
            anchors.verticalCenter: parent.verticalCenter
            iconText: "\uf062"
            tooltipText: "Set root one folder up"
            enabled: root.fsParent !== ""
            foreground: root.foreground
            accent: root.accent
            onClicked: if (root.fsParent) root.setRoot(root.fsParent)
          }

          Text {
            anchors.left: upButton.right
            anchors.leftMargin: Style.spacing.sm
            anchors.right: homeButton.visible ? homeButton.left
              : (pasteButton.visible ? pasteButton.left : hiddenToggleButton.left)
            anchors.rightMargin: Style.spacing.sm
            anchors.verticalCenter: parent.verticalCenter
            text: root.shortPath(root.fsPath)
            textFormat: Text.PlainText
            color: root.dim
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideLeft
          }

          Button {
            id: homeButton
            anchors.right: pasteButton.visible ? pasteButton.left : hiddenToggleButton.left
            anchors.rightMargin: Style.spacing.xs
            anchors.verticalCenter: parent.verticalCenter
            visible: root.fsPath !== Quickshell.env("HOME")
            iconText: "\uf015"
            tooltipText: "Back to home as root"
            foreground: root.foreground
            accent: root.accent
            onClicked: root.setRoot(Quickshell.env("HOME"))
          }

          Button {
            id: pasteButton
            anchors.right: hiddenToggleButton.left
            anchors.rightMargin: Style.spacing.xs
            anchors.verticalCenter: parent.verticalCenter
            visible: root.clipboardPath !== ""
            iconText: "\uf0ea"
            tooltipText: "Paste " + root.clipboardName + " here"
            foreground: root.foreground
            accent: root.accent
            onClicked: root.pasteClipboard()
          }

          Button {
            id: hiddenToggleButton
            anchors.right: newFolderButton.left
            anchors.rightMargin: Style.spacing.xs
            anchors.verticalCenter: parent.verticalCenter
            iconText: root.showHidden ? "\uf06e" : "\uf070"
            tooltipText: root.showHidden ? "Hide hidden files" : "Show hidden files"
            selected: root.showHidden
            foreground: root.foreground
            accent: root.accent
            onClicked: {
              root.showHidden = !root.showHidden
              root.refreshTree()
            }
          }

          Button {
            id: newFolderButton
            anchors.right: parent.right
            anchors.rightMargin: Style.spacing.sm
            anchors.verticalCenter: parent.verticalCenter
            iconText: "\uf07b"
            tooltipText: "New folder in " + root.shortPath(root.fsPath)
            foreground: root.foreground
            accent: root.accent
            onClicked: root.startNewFolder()
          }

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            height: 1
            color: root.faint
          }
        }

        Item {
          id: actionRow
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: explorerBar.bottom
          height: root.entryAction ? Style.space(48) : 0
          visible: root.entryAction !== ""
          clip: true

          TextField {
            id: actionField
            anchors.left: parent.left
            anchors.leftMargin: Style.spacing.sm
            anchors.right: actionCancelButton.left
            anchors.rightMargin: Style.spacing.xs
            anchors.verticalCenter: parent.verticalCenter
            placeholderText: root.entryAction === "mkdir" ? "New folder name" : "New name"
            maximumLength: 128
            foreground: root.foreground
            accent: root.accent
            onAccepted: root.commitEntryAction()
          }

          Button {
            id: actionCancelButton
            anchors.right: parent.right
            anchors.rightMargin: Style.spacing.sm
            anchors.verticalCenter: parent.verticalCenter
            iconText: "\uf00d"
            tooltipText: "Cancel"
            foreground: root.foreground
            accent: root.accent
            onClicked: {
              root.cancelEntryAction()
              inputField.forceActiveFocus()
            }
          }
        }

        ListView {
          id: entryList
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: actionRow.bottom
          anchors.bottom: explorerStatus.top
          clip: true
          model: root.fsRows
          boundsBehavior: Flickable.StopAtBounds

          QQC.ScrollBar.vertical: QQC.ScrollBar {}

          delegate: Rectangle {
            id: entryRow
            required property var modelData

            width: entryList.width
            height: Style.space(40)
            color: entryMouse.containsMouse
              ? Style.hoverFillFor(root.foreground, root.accent) : "transparent"

            Text {
              id: entryChevron
              anchors.left: parent.left
              anchors.leftMargin: Style.spacing.md + entryRow.modelData.depth * Style.space(18)
              anchors.verticalCenter: parent.verticalCenter
              width: Style.space(14)
              text: entryRow.modelData.dir
                ? (entryRow.modelData.expanded ? "\uf0d7" : "\uf0da") : ""
              textFormat: Text.PlainText
              color: root.dim
              font.family: Style.font.menuFamily
              font.pixelSize: Style.font.caption
            }

            Text {
              id: entryIcon
              anchors.left: entryChevron.right
              anchors.verticalCenter: parent.verticalCenter
              text: entryRow.modelData.dir ? "\uf07b" : "\uf15b"
              textFormat: Text.PlainText
              opacity: entryRow.modelData.hidden ? 0.55 : 1
              color: entryRow.modelData.dir ? root.accent : root.dim
              font.family: Style.font.menuFamily
              font.pixelSize: Style.font.body
            }

            Text {
              anchors.left: entryIcon.right
              anchors.leftMargin: Style.spacing.sm
              anchors.right: entryButtons.visible ? entryButtons.left : entrySize.left
              anchors.rightMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              text: entryRow.modelData.name
              textFormat: Text.PlainText
              opacity: entryRow.modelData.hidden ? 0.55 : 1
              color: root.isTabPath(entryRow.modelData.path) ? root.accent : root.foreground
              font.family: Style.font.menuFamily
              font.pixelSize: Style.font.body
              elide: Text.ElideRight
            }

            Text {
              id: entrySize
              anchors.right: parent.right
              anchors.rightMargin: Style.spacing.md
              anchors.verticalCenter: parent.verticalCenter
              visible: !entryButtons.visible && !entryRow.modelData.dir
              text: root.humanSize(entryRow.modelData.size)
              textFormat: Text.PlainText
              color: root.dim
              font.family: Style.font.menuFamily
              font.pixelSize: Style.font.caption
            }

            Row {
              id: entryButtons
              anchors.right: parent.right
              anchors.rightMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              spacing: 0
              visible: entryMouse.containsMouse || buttonsHover.hovered
                || root.confirmDeletePath === entryRow.modelData.path

              HoverHandler { id: buttonsHover }

              Button {
                visible: entryRow.modelData.dir
                iconText: "\uf05b"
                tooltipText: "Make this the root folder"
                foreground: root.foreground
                accent: root.accent
                onClicked: root.setRoot(entryRow.modelData.path)
              }
              Button {
                iconText: "\uf040"
                tooltipText: "Rename"
                foreground: root.foreground
                accent: root.accent
                onClicked: root.startRename(entryRow.modelData.path)
              }
              Button {
                iconText: "\uf0c5"
                tooltipText: "Copy"
                foreground: root.foreground
                accent: root.accent
                onClicked: root.copyEntry(entryRow.modelData.path)
              }
              Button {
                iconText: "\uf1f8"
                tooltipText: root.confirmDeletePath === entryRow.modelData.path
                  ? "Click again to move to trash" : "Move to trash"
                selected: root.confirmDeletePath === entryRow.modelData.path
                foreground: root.confirmDeletePath === entryRow.modelData.path
                  ? root.urgent : root.foreground
                accent: root.urgent
                onClicked: root.requestDelete(entryRow.modelData.path)
              }
            }

            MouseArea {
              id: entryMouse
              anchors.left: parent.left
              anchors.right: entryButtons.visible ? entryButtons.left : parent.right
              anchors.top: parent.top
              anchors.bottom: parent.bottom
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.activateEntry(entryRow.modelData)
            }

            Rectangle {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.bottom: parent.bottom
              height: 1
              color: root.faint
            }
          }

          Text {
            anchors.centerIn: parent
            width: parent.width - Style.spacing.panelPadding * 2
            visible: root.fsRows.length === 0 && !root.fsError
            text: root.hiddenAtRoot > 0
              ? "Only hidden files here — toggle the eye to see them"
              : "This folder is empty"
            textFormat: Text.PlainText
            color: root.dim
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.body
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
          }
        }

        Item {
          id: explorerStatus
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: root.fsError ? Style.space(40) : 0
          visible: root.fsError !== ""
          clip: true

          Text {
            anchors.fill: parent
            anchors.leftMargin: Style.spacing.md
            anchors.rightMargin: Style.spacing.md
            verticalAlignment: Text.AlignVCenter
            text: root.fsError
            textFormat: Text.PlainText
            color: root.urgent
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
          }
        }
      }

      Rectangle {
        anchors.left: explorer.right
        anchors.top: header.bottom
        anchors.bottom: parent.bottom
        width: 1
        color: root.faint
        z: 2
      }

      // ---------------------------------------------------- right pane
      Item {
        id: rightPane
        anchors.left: explorer.right
        anchors.leftMargin: 1
        anchors.right: parent.right
        anchors.top: header.bottom
        anchors.bottom: parent.bottom
        z: 2

        // ------------------------------------------------------- chat view
        ListView {
          id: chatList
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: chatFooter.top
          anchors.margins: Style.spacing.md
          visible: root.mainView === "chat"
          clip: true
          spacing: Style.spacing.sm
          model: chatModel
          boundsBehavior: Flickable.StopAtBounds

          QQC.ScrollBar.vertical: QQC.ScrollBar {}

          delegate: Item {
            id: messageRow
            required property var model

            width: chatList.width
            height: bubble.height

            // Hovering one of your own prompts offers to put it back in the
            // input, so a mistyped or half-thought message can be corrected
            // and sent again instead of retyped.
            Button {
              id: editPromptButton
              anchors.right: bubble.left
              anchors.rightMargin: Style.spacing.xs
              anchors.verticalCenter: bubble.verticalCenter
              visible: messageRow.model.role === "user"
                && (bubbleHover.hovered || editPromptHover.hovered)
              iconText: "\uf044"
              tooltipText: "Edit this prompt and send again"
              foreground: root.foreground
              accent: root.accent
              onClicked: root.editPrompt(messageRow.model.body)

              HoverHandler { id: editPromptHover }
            }

            Rectangle {
              id: bubble
              width: messageText.implicitWidth + Style.spacing.md * 2
              height: messageText.implicitHeight + Style.spacing.sm * 2
              anchors.right: messageRow.model.role === "user" ? parent.right : undefined
              anchors.left: messageRow.model.role === "user" ? undefined : parent.left
              radius: Style.cornerRadius
              color: messageRow.model.role === "user"
                ? Style.selectedFillFor(root.foreground, root.accent)
                : "transparent"

              HoverHandler { id: bubbleHover }

              Text {
                id: messageText
                x: Style.spacing.md
                y: Style.spacing.sm
                width: Math.min(implicitWidth, chatList.width * 0.85 - Style.spacing.md * 2)
                text: messageRow.model.body
                textFormat: Text.PlainText
                color: messageRow.model.role === "status" ? root.dim : root.foreground
                font.family: Style.font.menuFamily
                font.pixelSize: Style.font.body
                font.italic: messageRow.model.role === "status"
                wrapMode: Text.Wrap
              }
            }
          }

          Text {
            anchors.centerIn: parent
            width: parent.width - Style.spacing.panelPadding * 2
            visible: chatModel.count === 0 && !root.chatError && root.mainView === "chat"
            text: root.currentTab
              ? "Ask for changes to " + root.fileName(root.currentTab.path)
                + ".\nThe agent sees this one file and writes your changes straight into it.\nNothing else on the machine is loaded, and nothing else can be touched."
              : "Click a text file in the explorer to open it.\nWhatever you ask for here is written into the file you have open."
            textFormat: Text.PlainText
            color: root.dim
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.body
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
          }
        }

        // --------------------------------------------------- sessions view
        Item {
          id: sessionsView
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: chatFooter.top
          visible: root.mainView === "sessions"

          Text {
            id: sessionsHeading
            anchors.left: parent.left
            anchors.leftMargin: Style.spacing.md
            anchors.top: parent.top
            anchors.topMargin: Style.spacing.md
            text: "PREVIOUS CHATS"
            textFormat: Text.PlainText
            color: root.dim
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.caption
            font.bold: true
          }

          ListView {
            id: sessionsList
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: sessionsHeading.bottom
            anchors.topMargin: Style.spacing.sm
            anchors.bottom: parent.bottom
            clip: true
            model: root.sessionRows
            boundsBehavior: Flickable.StopAtBounds

            QQC.ScrollBar.vertical: QQC.ScrollBar {}

            delegate: Rectangle {
              id: sessionRow
              required property var modelData

              width: sessionsList.width
              height: Style.space(52)
              color: sessionMouse.containsMouse
                ? Style.hoverFillFor(root.foreground, root.accent) : "transparent"

              Text {
                anchors.left: parent.left
                anchors.leftMargin: Style.spacing.md
                anchors.right: sessionTime.left
                anchors.rightMargin: Style.spacing.sm
                anchors.top: parent.top
                anchors.topMargin: Style.space(8)
                text: root.cleanTitle(sessionRow.modelData.title)
                textFormat: Text.PlainText
                color: sessionRow.modelData.id === root.savedSessionId
                  ? root.accent : root.foreground
                font.family: Style.font.menuFamily
                font.pixelSize: Style.font.body
                font.bold: sessionRow.modelData.id === root.savedSessionId
                elide: Text.ElideRight
              }

              Text {
                anchors.left: parent.left
                anchors.leftMargin: Style.spacing.md
                anchors.bottom: parent.bottom
                anchors.bottomMargin: Style.space(7)
                text: root.shortPath(String(sessionRow.modelData.directory || ""))
                textFormat: Text.PlainText
                color: root.dim
                font.family: Style.font.menuFamily
                font.pixelSize: Style.font.caption
                elide: Text.ElideRight
              }

              Text {
                id: sessionTime
                anchors.right: parent.right
                anchors.rightMargin: Style.spacing.md
                anchors.verticalCenter: parent.verticalCenter
                text: root.relTime(sessionRow.modelData.updated)
                textFormat: Text.PlainText
                color: root.dim
                font.family: Style.font.menuFamily
                font.pixelSize: Style.font.caption
              }

              MouseArea {
                id: sessionMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.openSession(sessionRow.modelData.id, sessionRow.modelData.title)
              }

              Rectangle {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                height: 1
                color: root.faint
              }
            }

            Text {
              anchors.centerIn: parent
              visible: root.sessionRows.length === 0
              text: root.sessionsError || (sessionsProcess.running ? "Loading chats…" : "No chats yet")
              textFormat: Text.PlainText
              color: root.sessionsError ? root.urgent : root.dim
              font.family: Style.font.menuFamily
              font.pixelSize: Style.font.body
            }
          }
        }

        // ----------------------------------------------------- editor view
        Item {
          id: editorView
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: chatFooter.top
          visible: root.mainView === "editor"

          Item {
            id: editorBar
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: Style.space(44)

            // Tab strip: one chip per open file. Click an inactive chip to
            // switch; click the active chip's name to rename the file.
            Flickable {
              id: tabStrip
              anchors.left: parent.left
              anchors.leftMargin: Style.spacing.sm
              anchors.right: editorSaveButton.left
              anchors.rightMargin: Style.spacing.sm
              anchors.top: parent.top
              anchors.bottom: parent.bottom
              visible: !root.renamingTab
              contentWidth: tabRow.width
              clip: true
              boundsBehavior: Flickable.StopAtBounds

              Row {
                id: tabRow
                spacing: Style.spacing.xs
                anchors.verticalCenter: parent.verticalCenter

                Repeater {
                  model: root.editorTabs

                  delegate: Rectangle {
                    id: tabChip
                    required property var modelData
                    required property int index

                    readonly property bool active: index === root.activeTab
                    readonly property bool chipDirty: active ? root.activeDirty : modelData.dirty

                    width: chipLabel.implicitWidth + chipClose.width + Style.spacing.md * 2
                    height: Style.space(30)
                    radius: Style.cornerRadius
                    color: active
                      ? Style.selectedFillFor(root.foreground, root.accent)
                      : (chipHover.hovered
                        ? Style.hoverFillFor(root.foreground, root.accent) : "transparent")

                    HoverHandler { id: chipHover }

                    Text {
                      id: chipLabel
                      anchors.left: parent.left
                      anchors.leftMargin: Style.spacing.sm
                      anchors.verticalCenter: parent.verticalCenter
                      width: Math.min(implicitWidth, Style.space(150))
                      text: (tabChip.chipDirty ? "● " : "") + root.fileName(tabChip.modelData.path)
                      textFormat: Text.PlainText
                      color: tabChip.chipDirty ? root.accent : root.foreground
                      font.family: Style.font.menuFamily
                      font.pixelSize: Style.font.caption
                      elide: Text.ElideMiddle

                      MouseArea {
                        anchors.fill: parent
                        cursorShape: tabChip.active ? Qt.IBeamCursor : Qt.PointingHandCursor
                        onClicked: {
                          if (!tabChip.active) {
                            root.switchTab(tabChip.index)
                            return
                          }
                          root.renamingTab = true
                          tabRenameField.text = root.fileName(tabChip.modelData.path)
                          tabRenameField.forceActiveFocus()
                          tabRenameField.selectAll()
                        }
                      }
                    }

                    Text {
                      id: chipClose
                      anchors.left: chipLabel.right
                      anchors.leftMargin: Style.spacing.xs
                      anchors.verticalCenter: parent.verticalCenter
                      width: Style.space(16)
                      text: "\uf00d"
                      textFormat: Text.PlainText
                      color: closeHover.hovered ? root.urgent : root.dim
                      font.family: Style.font.menuFamily
                      font.pixelSize: Style.font.caption

                      HoverHandler { id: closeHover }

                      MouseArea {
                        anchors.fill: parent
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.closeTab(tabChip.index)
                      }
                    }
                  }
                }
              }
            }

            TextField {
              id: tabRenameField
              anchors.left: parent.left
              anchors.leftMargin: Style.spacing.sm
              anchors.right: editorSaveButton.left
              anchors.rightMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              visible: root.renamingTab
              placeholderText: "New file name"
              maximumLength: 128
              foreground: root.foreground
              accent: root.accent
              onAccepted: root.renameActiveTab(text)
              Keys.onPressed: function(event) {
                if (event.key === Qt.Key_Escape) {
                  root.renamingTab = false
                  editorArea.forceActiveFocus()
                  event.accepted = true
                }
              }
            }

            Button {
              id: editorSaveButton
              anchors.right: editorCloseButton.left
              anchors.rightMargin: Style.spacing.xs
              anchors.verticalCenter: parent.verticalCenter
              text: "Save"
              tooltipText: "Save (Ctrl+S)"
              enabled: root.activeDirty
              selected: root.activeDirty
              foreground: root.foreground
              accent: root.accent
              fontSize: Style.font.caption
              onClicked: root.saveEditor()
            }

            Button {
              id: editorCloseButton
              anchors.right: parent.right
              anchors.rightMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              iconText: "\uf00d"
              tooltipText: root.activeDirty ? "Close tab without saving" : "Close tab"
              foreground: root.foreground
              accent: root.accent
              onClicked: root.closeTab(root.activeTab)
            }

            Rectangle {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.bottom: parent.bottom
              height: 1
              color: root.faint
            }
          }

          Text {
            visible: root.editorError !== ""
            anchors.left: parent.left
            anchors.leftMargin: Style.spacing.md
            anchors.right: parent.right
            anchors.rightMargin: Style.spacing.md
            anchors.top: editorBar.bottom
            anchors.topMargin: Style.spacing.xs
            text: root.editorError
            textFormat: Text.PlainText
            color: root.urgent
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
          }

          QQC.ScrollView {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: editorBar.bottom
            anchors.topMargin: root.editorError ? Style.space(22) : 0
            anchors.bottom: parent.bottom
            clip: true

            QQC.TextArea {
              id: editorArea
              color: root.foreground
              selectionColor: Style.selectedFillFor(root.foreground, root.accent)
              selectedTextColor: root.foreground
              placeholderText: root.editorLoading ? "Loading…" : ""
              placeholderTextColor: root.dim
              font.family: "monospace"
              font.pixelSize: Style.font.body
              wrapMode: TextEdit.NoWrap
              tabStopDistance: 32
              background: Rectangle { color: "transparent" }
              onTextChanged: {
                if (!root.editorGuard && !root.editorLoading && root.mainView === "editor")
                  root.activeDirty = true
              }
              Keys.onPressed: function(event) {
                if (event.key === Qt.Key_S && (event.modifiers & Qt.ControlModifier)) {
                  root.saveEditor()
                  event.accepted = true
                } else if (event.key === Qt.Key_Escape) {
                  inputField.forceActiveFocus()
                  event.accepted = true
                }
              }
            }
          }
        }

        // -------------------------------------------------- minimized view
        Item {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: chatFooter.top
          visible: root.mainView === "min"

          Text {
            anchors.centerIn: parent
            width: parent.width - Style.spacing.panelPadding * 2
            text: root.unreadReply
              ? "Your agent replied — expand the chat to read it."
              : (chatProcess.running
                ? "Chat minimized — the agent is working…"
                : "Chat minimized. You can keep messaging below.")
            textFormat: Text.PlainText
            color: root.unreadReply ? root.foreground : root.dim
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.body
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
          }
        }

        // ------------------------------------------------- message bar
        // Always present: the agent stays reachable from every view.
        Item {
          id: chatFooter
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: Style.space(94) + (root.chatError ? Style.space(28) : 0)

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: 1
            color: root.faint
          }

          Text {
            anchors.left: parent.left
            anchors.leftMargin: Style.spacing.md
            anchors.right: parent.right
            anchors.rightMargin: Style.spacing.md
            anchors.top: parent.top
            anchors.topMargin: Style.spacing.xs
            visible: root.chatError !== ""
            text: root.chatError
            textFormat: Text.PlainText
            color: root.urgent
            font.family: Style.font.menuFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
          }

          // ---- controls row: view toggles, agent and model pickers -------
          Item {
            id: controlsRow
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: inputField.top
            anchors.bottomMargin: Style.spacing.xs
            height: Style.space(32)

            Button {
              id: expandButton
              anchors.left: parent.left
              anchors.leftMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              iconText: root.mainView === "chat" ? "\uf078" : "\uf077"
              tooltipText: root.mainView === "chat" ? "Minimize chat" : "Expand chat"
              selected: root.unreadReply
              foreground: root.unreadReply ? root.accent : root.foreground
              accent: root.accent
              onClicked: root.toggleChatExpanded()
            }

            Button {
              id: editorReturnButton
              anchors.left: expandButton.right
              anchors.leftMargin: Style.spacing.xs
              anchors.verticalCenter: parent.verticalCenter
              visible: root.editorTabs.length > 0 && root.mainView !== "editor"
              iconText: "\uf044"
              tooltipText: root.currentTab
                ? "Back to " + root.fileName(root.currentTab.path) : "Back to editor"
              foreground: root.anyTabDirty ? root.accent : root.foreground
              accent: root.accent
              onClicked: root.mainView = "editor"
            }

            // Model picker — floats upward from the button
            Item {
              id: modelPicker
              anchors.left: editorReturnButton.visible
                ? editorReturnButton.right : expandButton.right
              anchors.leftMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              width: modelPickerButton.implicitWidth
              height: parent.height

              Button {
                id: modelPickerButton
                anchors.verticalCenter: parent.verticalCenter
                text: root.modelOptions.reduce(function(acc, opt) {
                  return opt.value === root.modelId ? opt.label : acc
                }, root.modelId)
                tooltipText: "Choose model"
                fontSize: Style.font.caption
                selected: root.modelMenuOpen
                foreground: root.modelMenuOpen ? root.accent : root.dim
                accent: root.accent
                onClicked: root.modelMenuOpen = !root.modelMenuOpen
              }
            }

            // The file every message in this chat is about. Named here so it
            // is never a guess which one the agent is going to write into.
            Button {
              id: targetChip
              anchors.left: modelPicker.right
              anchors.leftMargin: Style.spacing.sm
              anchors.verticalCenter: parent.verticalCenter
              visible: root.currentTab !== null
              iconText: "\uf15c"
              // Button text does not elide, so a long name is cut here
              // rather than pushing the row past the edge of the card.
              text: root.currentTab ? root.ellipsize(root.fileName(root.currentTab.path), 30) : ""
              tooltipText: root.currentTab
                ? "This chat writes into " + root.shortPath(root.currentTab.path)
                : ""
              fontSize: Style.font.caption
              foreground: root.dim
              accent: root.accent
              onClicked: root.mainView = "editor"
            }
          }

          TextField {
            id: inputField
            anchors.left: parent.left
            anchors.leftMargin: Style.spacing.md
            anchors.right: sendButton.left
            anchors.rightMargin: Style.spacing.sm
            anchors.bottom: parent.bottom
            anchors.bottomMargin: Style.spacing.sm
            placeholderText: chatProcess.running
              ? "The agent is working — Esc or the stop button halts it"
              : (root.currentTab
                ? "Tell the agent what to write in " + root.fileName(root.currentTab.path)
                : "Open a file — the agent writes into the file you have open")
            maximumLength: 4000
            foreground: root.foreground
            accent: root.accent
            onAccepted: root.sendMessage()
            Keys.onPressed: function(event) {
              // Esc while the agent runs stops it rather than closing.
              if (event.key === Qt.Key_Escape && chatProcess.running) {
                root.stopAgent()
                event.accepted = true
              }
            }
          }

          // Send doubles as stop while a run is in flight, so the control
          // you reach for is always the one that acts on the current state.
          Button {
            id: sendButton
            anchors.right: parent.right
            anchors.rightMargin: Style.spacing.md
            anchors.verticalCenter: inputField.verticalCenter
            iconText: chatProcess.running ? "\uf04d" : "\uf1d8"
            tooltipText: chatProcess.running
              ? "Stop the agent (Esc)" : "Send (Enter)"
            selected: chatProcess.running
            focusable: true
            foreground: chatProcess.running ? root.urgent : root.foreground
            accent: chatProcess.running ? root.urgent : root.accent
            onClicked: {
              if (chatProcess.running) root.stopAgent()
              else root.sendMessage()
            }
          }
        }

        // ---------------------------------------------- floating pickers
        // Parented to rightPane rather than the 32px control row: Qt Quick
        // paints a child that overflows its parent but never hit-tests it,
        // so a menu nested in the row rose into the transcript and went
        // dead to the mouse. Here the whole menu sits inside its parent.
        BorderSurface {
          id: modelMenu
          visible: root.modelMenuOpen
          x: Math.min(modelPicker.x, rightPane.width - width - Style.spacing.md)
          anchors.bottom: chatFooter.top
          anchors.bottomMargin: Style.spacing.xs
          width: Style.space(230)
          height: modelColumn.implicitHeight + Style.spacing.sm * 2
          color: root.background
          borderSpec: Border.surfaceSpec("popups", "border", root.border,
            Math.max(1, Style.normalBorderWidth))
          radius: Style.cornerRadius
          z: 60

          Column {
            id: modelColumn
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Style.spacing.sm
            anchors.rightMargin: Style.spacing.sm

            Repeater {
              model: root.modelOptions

              delegate: Rectangle {
                id: modelOption
                required property var modelData

                width: modelColumn.width
                height: Style.space(30)
                radius: Style.cornerRadius
                color: modelData.value === root.modelId
                  ? Style.selectedFillFor(root.foreground, root.accent)
                  : (modelOptionMouse.containsMouse
                    ? Style.hoverFillFor(root.foreground, root.accent) : "transparent")

                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: Style.spacing.sm
                  anchors.verticalCenter: parent.verticalCenter
                  text: modelOption.modelData.label
                  textFormat: Text.PlainText
                  color: modelOption.modelData.value === root.modelId
                    ? root.accent : root.foreground
                  font.family: Style.font.menuFamily
                  font.pixelSize: Style.font.caption
                }

                MouseArea {
                  id: modelOptionMouse
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: {
                    root.modelId = modelOption.modelData.value
                    root.modelMenuOpen = false
                  }
                }
              }
            }
          }
        }
      }
    }
  }
}
