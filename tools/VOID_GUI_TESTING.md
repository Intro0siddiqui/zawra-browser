# GUI / WM Testing (Void Linux Only)

This environment runs **River** (Wayland) with **kwm** (not Sway).

Only when working locally in the **Void Linux** environment, use these installed Wayland tools for real pixel/UI testing instead of headless mode:

- **`grim`**: Capture screenshots of the Wayland output to visually verify rendering.
- **`wtype`**: Simulate keyboard input on Wayland (use `kill -TERM $ZAWRA_PID` to close test `zawra` instances rather than global WM close shortcuts).
- **`slurp` / `wl-copy`**: Region selection and Wayland clipboard (`wl-clipboard`).
