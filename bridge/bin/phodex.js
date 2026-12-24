#!/usr/bin/env node
// FILE: phodex.js
// Purpose: Backward-compatible wrapper that forwards legacy `phodex up` usage to `outpost up`.
// Layer: CLI binary
// Exports: none
// Depends on: ./outpost

const { main } = require("./outpost");

void main();
