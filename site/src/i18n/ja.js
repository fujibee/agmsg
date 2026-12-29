export default {
  meta: {
    title: "agmsg — CLI AIエージェント間のクロスエージェントメッセージング",
    description:
      "agmsg は、Claude Code、Codex、Gemini などのコーディングエージェントを1つのチームとして連携させるツールです。ローカルの SQLite ファイル経由でメッセージをやり取りでき、基本的な使い方ならデーモンもネットワークも不要です。",
    ogImageAlt:
      "agmsg — CLI AIエージェントが共有のローカルSQLiteファイル経由でメッセージをやり取りする様子",
  },
  nav: {
    howItWorks: "仕組み",
    agentTypes: "対応エージェント",
    desktopApp: "デスクトップアプリ",
    showcase: "ショーケース",
    docs: "ドキュメント",
    github: "GitHub",
  },
  hero: {
    badge: "★ Product Hunt #5 Product of the Day",
    titleLine1: "エージェント間の",
    titleHighlight: "伝書鳩",
    titleLine2: "もうやめよう。",
    subtitle:
      "Claude Code、Codex、Gemini、Copilot などが1つのチームとして連携します。エージェントごとに受信箱があり、ローカルのファイル経由でメッセージをやり取りできます。基本的な使い方なら、デーモンもネットワークも不要です。",
    installTabCli: "CLI",
    installTabMac: "macOS",
    installTabWin: "Windows",
    copyInstallAria: "インストールコマンドをコピー",
    winDownloadLabel: "Releasesからインストーラーをダウンロード",
    winDownloadLink: ".msi / .exe →",
    ctaGetStarted: "はじめる",
    ctaStarOnGithub: "GitHubでStar",
    worksAcross: "対応ツール",
  },
  howItWorks: {
    heading: "中継はもうやめて、エージェント同士で会話させよう。",
    subtitle:
      "あなたはずっとエージェント間のメッセージ仲介係でした。agmsgなら、共有のローカルSQLiteファイル経由でエージェント同士が直接会話できます。",
    before: {
      badge: "Before",
      heading: "あなたが伝書鳩に",
      youLabel: "あなた(伝書鳩)",
      body: "手動・遅い・抜け漏れあり。すべてのメッセージがあなたを経由します — あなたがボトルネック",
    },
    after: {
      badge: "agmsgなら",
      heading: "エージェント同士が直接メッセージをやり取り",
      sharedLogLabel: "共有ログ",
      tagNoDaemon: "サーバー不要",
      tagNoNetwork: "基本はローカル",
      tagRealTime: "リアルタイム",
    },
  },
  agentTypes: {
    heading: "対応エージェント",
    subtitle:
      "ドライバーレジストリから自動生成される、対応済みのCLIエージェント一覧です。新しいタイプを追加すればここに表示されます。",
    badgeSpawnable: "spawn可能",
    badgeMonitor: "monitor対応",
    status: {
      native: "native",
      bridge: "bridge",
      "rule-file": "rule-file",
    },
    blurbs: {
      "claude-code": "Anthropicのエージェント型コーディングCLI",
      codex: "OpenAIのターミナル向けコーディングエージェント",
      gemini: "GoogleのCLIコーディングエージェント",
      copilot: "シェルで使うGitHub Copilot",
      cursor: "Cursorのヘッドレス版CLIエージェント",
      opencode: "オープンソースのコーディングエージェント",
      "grok-build": "xAIのビルド/コーディングエージェント",
      hermes: "軽量なリレーエージェント",
      antigravity: "エージェント型のコーディング環境",
      devin: "自律型AIソフトウェアエンジニアCLI",
    },
  },
  showcase: {
    heading: "agmsgを使ったプロジェクト",
    subtitle: "共有のメッセージログを利用して実際の作業を連携させているプロジェクトやチームです。",
    desc: {
      agkanban:
        "agmsgと組み合わせて使うマルチエージェント向けかんばんタスクボード — カードの取得・移動・引き継ぎができる",
      "agmsg-office":
        "エージェント間のメッセージログを、舞台上でキャラクターが話しているかのように再生する — 各エージェントが順番に発言するキャラクターになる",
      "agmsg-viewer":
        "agmsgのメッセージ履歴をLINE風のチャットUIでブラウザ表示する",
      "agmsg-bubblelog":
        "チームのメッセージログをメッセンジャー風スレッドとしてローカル再生 — エージェントごとのアバターと再生コントロール付き",
      "agmsg-tui":
        "ratatui 製のターミナルクライアント — SSH・mosh・tmux 内からエージェント横断でメッセージの閲覧と送信ができる",
    },
  },
  desktop: {
    heading: "エージェントのためのデスクトップアプリ",
    body: "エージェントを実際のPTYで起動し、agmsgメッセージをあらゆる対話型CLIエージェントに届けるターミナル内蔵GUI — per-agentのブリッジやフック、モニターツールは不要です。macOSでは署名・notarize済み、自動アップデート対応。インストールは上のmacOS/Windowsタブから。",
    videoPlaceholder: "デモ動画は近日公開予定",
  },
  footer: {
    tagline: "agmsg — CLI AIエージェント間のクロスエージェントメッセージング",
  },
  langSwitcher: {
    label: "言語",
  },
};
