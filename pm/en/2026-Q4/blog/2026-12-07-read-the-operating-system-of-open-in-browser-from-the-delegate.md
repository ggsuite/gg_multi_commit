<!--
@license
Copyright (c) ggsuite

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Read the operating system of OpenInBrowser from the delegate

## Motivation

- gg runs embedded as well, compiled to WebAssembly, where `Platform` of
  `dart:io` does not exist.
- `OpenInBrowser` read the operating system from there when it was created,
  and stopped the embedded gg at its start.

## Strategy

- Read the operating system from `GgPlatformDelegate`, which the host
  fills.
- Keep the behavior on the native platforms unchanged.

## OpenInBrowser

- The default operating system comes from `GgPlatformDelegate.current`.
- A test checks that a delegate of its own is used.

## Open Points

- None.
