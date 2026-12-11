# Kernova documentation

| Document | Read it when |
|----------|--------------|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Making a structural change — the component map: which type owns a behavior, and the seams between them |
| [CLIPBOARD.md](CLIPBOARD.md) | Designing or extending host↔guest copy/paste — the rules every clipboard design is held to: no Kernova-imposed size bound, pay on consume, and what a copy may read |
| [LIVE-VERIFICATION.md](LIVE-VERIFICATION.md) | Checking a change in the running app — against a guest, or through App Intents from Spotlight and Shortcuts |
| [NETWORKING.md](NETWORKING.md) | Changing how a guest attaches to a network or is reached from one — the exposure, IP-display, MAC-uniqueness, and network-membership principles |
| [RELEASING.md](RELEASING.md) | Cutting a release — the ordered TestFlight steps |
| [research/](research/) | Following a citation from code or a doc to its finding and method |

Writing UI: the tokens and atom factories carry their contracts in their `///` — `KernovaCore/Sources/KernovaUI/Utilities/DesignTokens.swift` (spacing, radii, alpha, status colors, type), `KernovaCore/Sources/KernovaUI/Views/Shared/GroupedFormStyle.swift` (grouped-form cards, rows, lock hints, banners, scrolling), `KernovaKit/Sources/KernovaAppKitShared/CalloutStyle.swift` (popover rows), `KernovaCore/Sources/KernovaUI/Views/Creation/WizardStyle.swift` (the creation wizard), and `KernovaCore/Sources/KernovaUI/Utilities/SheetAlert.swift` (confirmation alerts).
