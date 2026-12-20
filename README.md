<p align="center">
    <picture>
        <source media="(prefers-color-scheme: dark)" srcset="assets/nimble-lockup-mono-outline-on-dark.svg">
        <source media="(prefers-color-scheme: light)" srcset="assets/nimble-lockup-mono-outline-on-light.svg">
        <img alt="nimble" src="assets/nimble-lockup-mono-outline-on-light.svg" width="460">
    </picture>
</p>

<p align="center">
    <em>An input automation toolkit for Windows and Linux.</em>
</p>

<p align="center">
    <a href="build.zig.zon"><img alt="zig" src="https://img.shields.io/badge/zig-0.17.1%2B-blue.svg?style=flat-square"></a>
    <a href="LICENSE"><img alt="license" src="https://img.shields.io/badge/license-MIT-blue.svg?style=flat-square"></a>
</p>

<br>

An input automation toolkit for Windows and Linux. The toolkit covers keyboard and mouse hooks, hotkeys, chords, key sequences, macros, timers, clipboard access, and input synthesis, and a middleware chain can remap, block, or log events before they reach a binding. The Linux backend works below the display server, so it behaves the same on Wayland and X11, and the `nimbled` daemon lets an application bind keys without access to the input devices. A two-second hold of both Shift keys releases a grab, so a stuck application cannot lock a person out of the machine.
