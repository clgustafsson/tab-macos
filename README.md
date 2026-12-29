# Tab

A macOS window switcher that replaces Cmd+Tab. It lists and lets you open individual windows (including minimized ones). You can also close induvidual windows of apps with Cmd+W or all windows with Cmd+Q. Built to be simple and lightweight.

![Tab](app.png)

## Install

Requires macOS and the Xcode command line tools (`xcode-select --install`).

```sh
git clone git@github.com:clgustafsson/tab.git
cd tab
./build.sh
open Tab.app
```

On first launch, grant **Accessibility** and **Input Monitoring** permissions in System Settings > Privacy & Security. Tab runs from the menu bar and has no Dock icon.

## Keys

| Key | Action |
| --- | --- |
| Cmd+Tab | Open the switcher |
| Tab, arrow keys | Move the selection |
| Release Cmd | Switch to the selected window |
| Cmd+W | Close the selected window |
| Cmd+Q | Quit the selected app |
| Esc | Cancel |
