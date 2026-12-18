# Permissions

## macOS

| Permission | Why | When |
| :- | :- | :- |
| Microphone | To hear you | First launch |
| App control | To type into other apps | First launch |
| Screen Recording | For "screenshot" and "screen record" | First time you use them |

On macOS 27 and later, app control is in System Settings, Privacy and Security, **System and App Protection Override**. Select Saysy and press **Choose Apps** to pick the apps it may type into. On macOS 13 to 26 it is the Accessibility list. If you talk into an app Saysy is not allowed to use, nothing is typed or copied, and Saysy offers a button that opens the right page.

## Windows and Linux

| Permission | Windows | Linux |
| :- | :- | :- |
| Microphone | Windows privacy settings | Usually allowed |
| Typing into other apps | Not needed | Works on X11. Some Wayland desktops block it |
| Screen recording | Needs ffmpeg | X11, needs ffmpeg |

[Back to README](../README.md)
