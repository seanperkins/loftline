---
schemaVersion: 1
slug: loftline
title: "LoftLine"
tagline: "Native macOS CAD/CAM for CNC routers: design, toolpaths, 3D preview, G-code."
why: "I wanted a native Mac replacement for VCarve Pro for my Avid CNC PRO6096 instead of bouncing through Windows for every cut. Putting design, toolpaths, 3D previews and pre-flight G-code checks in one Swift app also made it possible to let AI assistants safely inspect and edit open CNC jobs."
kind: making
tags: ["macos", "cnc", "swift"]
launched: 2026-10-20
links:
  repo: https://github.com/seanperkins/loftline
  other:
    - label: "loftline.app"
      url: https://loftline.app
      primary: true
    - label: "Download (macOS)"
      url: https://github.com/seanperkins/loftline/releases/latest
facts:
  platform: ["macOS 14+ (Apple Silicon)"]
  tech: ["Swift", "SwiftPM"]
  builtWith: "Swift, written with Claude Code"
---

- Draw or import a design: shapes, a Bézier pen, text in any installed font, and SVG, DXF, EPS, AI and PDF imports, plus STL and OBJ models.
- Set up profile, pocket, drilling, V-carve, inlay, fluting, texture and 3D relief toolpaths, each drawn over the design as soon as it is calculated.
- Scrub or step through a 3D material-removal preview with run-time estimates before anything reaches the router.
- Exports pre-flight checked G-code (catching missing tabs, cuts past stock, tool collisions, and clamp rapids), plus a CLI and an MCP server for AI assistants.
