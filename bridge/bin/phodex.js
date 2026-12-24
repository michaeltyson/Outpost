#!/usr/bin/env node
// Modified by Michael Tyson for Outpost.
// FILE: phodex.js
// Purpose: Backward-compatible wrapper that forwards legacy `phodex up` usage to `outpost up`.
// Layer: CLI binary
// Exports: none
// Depends on: ./outpost

const { main } = require("./outpost");

void main();
