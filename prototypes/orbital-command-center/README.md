# J.A.R.V.I.S. — Orbital Command Center Prototype

This is an isolated visual prototype on the `prototype/orbital-command-center` branch.

## Locked design decisions
- Composition: immersive orbital screen.
- Central object: planetary intelligence sphere.
- Visual language: deep-space black/navy, electric blue/cyan, restrained amber.
- Perimeter HUD panels; the planet remains the dominant visual.
- Prototype data is illustrative and is not connected to production services.

## What is included
- Procedural planetary texture, atmosphere and orbital paths.
- Low-power Three.js scene with pointer rotation, wheel zoom, recenter and rotation toggle.
- Interactive perimeter nodes and module buttons with explanatory preview panels.
- Desktop three-column composition and responsive mobile layout.
- Explicit demo-data and no-production-connection labels.

## Preview
Open `prototypes/orbital-command-center/index.html` in a modern browser with an internet connection (Three.js is loaded from jsDelivr). No build step is required.

## Safety boundary
This branch is based on the approved production commit but does not modify the default branch or production website. It contains no Supabase credentials, Gemini keys, customer data, or live integration calls. Live data integration is out of scope until the visual prototype is reviewed and approved.

## Known limitations
- The planet uses a generated illustrative surface, not real geographic imagery.
- Dashboard values are static demo values.
- Three.js is loaded from a CDN; offline rendering is not supported.
- This is a visual interaction prototype, not a production-ready operational dashboard.
