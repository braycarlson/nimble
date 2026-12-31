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

<p align="center">
    <a href="https://braycarlson.github.io/nimble/"><strong>Website</strong></a>
    &middot;
    <a href="examples"><strong>Examples</strong></a>
</p>

<br>

nimble provides hotkeys, chords, key sequences, macros and timers for the keyboard and mouse. It supports low-level hooks, remapping and input synthesis. The Linux backend operates below the display server, and it supports both Wayland and X11. If an application stops responding while it blocks the keyboard, hold both Shift keys for two seconds to release it.
