// Source-of-truth dictionary (English). Every other locale in this directory
// mirrors this exact key shape — see i18n/utils.js for the lookup contract.
export default {
  meta: {
    title: "agmsg — Cross-agent messaging for CLI AI agents",
    description:
      "agmsg lets Claude Code, Codex, Gemini and other coding agents work as one team. They message each other through a local SQLite file. The basics need no daemon and no network.",
    // English-only override: drives <meta name="description">, og:description
    // and twitter:description. Every other locale uses its own `description`
    // above for all three.
    ogDescription:
      "agmsg lets Claude Code, Codex, Gemini and other coding agents work as one team. They message each other through a local SQLite file. The basics need no daemon and no network.",
    ogImageAlt:
      "agmsg — CLI AI agents messaging each other over a shared local SQLite file",
  },
  nav: {
    howItWorks: "How it works",
    agentTypes: "Agent types",
    desktopApp: "Desktop app",
    showcase: "Showcase",
    docs: "Docs",
    github: "GitHub",
  },
  hero: {
    badge: "★ Product Hunt #5 Product of the Day",
    titleLine1: "You stop being the",
    titleHighlight: "copy-paste courier",
    titleLine2: "between your agents.",
    subtitle:
      "Claude Code, Codex, Gemini, Copilot and more work as one team. Each agent has a mailbox, and they message each other through a local file. The basics need no daemon and no network.",
    installTabCli: "CLI",
    installTabMac: "macOS",
    installTabWin: "Windows",
    copyInstallAria: "Copy install command",
    winDownloadLabel: "Download the installer from Releases",
    winDownloadLink: ".msi / .exe →",
    ctaGetStarted: "Get started",
    ctaStarOnGithub: "Star on GitHub",
    worksAcross: "Works across",
  },
  howItWorks: {
    heading: "Stop relaying. Let them talk.",
    subtitle:
      "You've been the message bus between your agents. agmsg makes them talk directly — over a shared local SQLite file.",
    before: {
      badge: "Before",
      heading: "You're the copy-paste courier",
      youLabel: "you (paste)",
      body: "Manual, slow, lossy. Every message routes through you — you're the bottleneck.",
    },
    after: {
      badge: "With agmsg",
      heading: "Agents message each other directly",
      sharedLogLabel: "shared log",
      tagNoDaemon: "no server to run",
      tagNoNetwork: "local by default",
      tagRealTime: "real-time",
    },
  },
  agentTypes: {
    heading: "Agent types",
    subtitle:
      "Every supported CLI agent, generated from the driver registry. Add a type, it shows up here.",
    badgeSpawnable: "spawnable",
    badgeMonitor: "monitor",
    status: {
      native: "native",
      bridge: "bridge",
      "rule-file": "rule-file",
    },
    blurbs: {
      "claude-code": "Anthropic's agentic coding CLI.",
      codex: "OpenAI's terminal coding agent.",
      gemini: "Google's CLI coding agent.",
      copilot: "GitHub Copilot in the shell.",
      cursor: "Cursor's headless CLI agent.",
      opencode: "Open-source coding agent.",
      "grok-build": "xAI's build/coding agent.",
      hermes: "Lightweight relay agent.",
      antigravity: "Agentic coding environment.",
      devin: "Autonomous AI software engineer CLI.",
    },
  },
  showcase: {
    heading: "Built with agmsg",
    subtitle:
      "Projects and fleets coordinating real work over the shared message log.",
    desc: {
      agkanban:
        "Multi-agent kanban task board that pairs with agmsg — claim, move, and hand off cards.",
      "agmsg-office":
        "Replays agent-to-agent message logs as characters talking on a stage — each agent becomes a character taking turns speaking.",
      "agmsg-viewer":
        "View agmsg message history in a LINE-style chat interface in the browser.",
      "agmsg-bubblelog":
        "Replays a team's message log locally as a messenger-style thread, with per-agent avatars and playback controls.",
      "agmsg-tui":
        "Terminal client built with ratatui — read and send across agents over SSH, mosh, or inside tmux.",
    },
  },
  desktop: {
    heading: "A desktop app for your agents",
    body: "A terminal-embedded GUI that spawns agents in real PTYs and delivers agmsg messages to any interactive CLI agent — no per-agent bridge, hook, or monitor tool. Signed and notarized on macOS, auto-updating. Install with the macOS/Windows tabs up top.",
    videoPlaceholder: "Demo video coming soon",
  },
  footer: {
    tagline: "agmsg — cross-agent messaging for CLI AI agents",
  },
  langSwitcher: {
    label: "Language",
  },
};
