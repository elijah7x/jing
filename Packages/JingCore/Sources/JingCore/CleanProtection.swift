import Darwin
import Foundation

// Snapshot of Vendor/Mole/lib/core/{app_protection_data,app_protection,file_ops}.sh.
// Shell case patterns match across slashes. Keep the original case for bundle rules.
private enum MoleProtectionPatterns {
    static let data = [
        "com.tencent.inputmethod.QQInput",
        "com.sogou.inputmethod.*",
        "com.baidu.inputmethod.*",
        "com.googlecode.rimeime.*",
        "im.rime.*",
        "*.inputmethod",
        "*.InputMethod",
        "*IME",
        "com.nektony.*",
        "com.macpaw.*",
        "com.freemacsoft.AppCleaner",
        "com.omnigroup.omnidisksweeper",
        "com.daisydiskapp.*",
        "com.tunabellysoftware.*",
        "com.grandperspectiv.*",
        "com.binaryfruit.*",
        "com.1password.*",
        "com.agilebits.*",
        "com.lastpass.*",
        "com.dashlane.*",
        "com.bitwarden.*",
        "com.keepassx.*",
        "org.keepassx.*",
        "org.keepassxc.*",
        "com.authy.*",
        "com.yubico.*",
        "com.jetbrains.*",
        "JetBrains*",
        "com.microsoft.VSCode",
        "com.visualstudio.code.*",
        "com.sublimetext.*",
        "com.sublimehq.*",
        "com.microsoft.VSCodeInsiders",
        "com.apple.dt.Xcode",
        "com.coteditor.CotEditor",
        "com.macromates.TextMate",
        "com.panic.Nova",
        "abnerworks.Typora",
        "com.uranusjr.macdown",
        "com.todesktop.*",
        "Cursor",
        "com.anthropic.claude*",
        "Claude",
        "com.openai.chat*",
        "ChatGPT",
        "com.openai.codex",
        "Codex",
        "codex-runtimes",
        "com.ollama.ollama",
        "Ollama",
        "com.lmstudio.lmstudio",
        "LM Studio",
        "co.supertool.chatbox",
        "page.jan.jan",
        "com.huggingface.huggingchat",
        "Gemini",
        "com.perplexity.Perplexity",
        "com.drawthings.DrawThings",
        "com.divamgupta.diffusionbee",
        "com.exafunction.windsurf",
        "com.quora.poe.electron",
        "chat.openai.com.*",
        "com.sequelpro.*",
        "com.sequel-ace.*",
        "com.tinyapp.*",
        "com.dbeaver.*",
        "com.navicat.*",
        "com.mongodb.compass",
        "com.redis.RedisInsight",
        "com.pgadmin.pgadmin4",
        "com.eggerapps.Sequel-Pro",
        "com.valentina-db.Valentina-Studio",
        "com.dbvis.DbVisualizer",
        "com.postmanlabs.mac",
        "com.konghq.insomnia",
        "com.CharlesProxy.*",
        "com.proxyman.*",
        "com.getpaw.*",
        "com.luckymarmot.Paw",
        "com.charlesproxy.charles",
        "com.telerik.Fiddler",
        "com.usebruno.app",
        "com.clash.*",
        "ClashX*",
        "clash-*",
        "Clash-*",
        "*-clash",
        "*-Clash",
        "clash.*",
        "Clash.*",
        "clash_*",
        "*clash-verge*",
        "*Clash-Verge*",
        "clashverge*",
        "ClashVerge*",
        "com.nssurge.surge-mac",
        "*surge*",
        "*Surge*",
        "mihomo*",
        "*openvpn*",
        "*OpenVPN*",
        "net.openvpn.*",
        "*ShadowsocksX-NG*",
        "com.qiuyuzhou.*",
        "*v2ray*",
        "*V2Ray*",
        "*v2box*",
        "*V2Box*",
        "*nekoray*",
        "*sing-box*",
        "*OneBox*",
        "*hiddify*",
        "*Hiddify*",
        "*loon*",
        "*Loon*",
        "*quantumult*",
        "*tailscale*",
        "io.tailscale.*",
        "*zerotier*",
        "com.zerotier.*",
        "*1dot1dot1dot1*",
        "*cloudflare*warp*",
        "org.amnezia.*",
        "*amnezia*",
        "*Amnezia*",
        "com.wireguard.*",
        "*wireguard*",
        "*WireGuard*",
        "*nordvpn*",
        "*expressvpn*",
        "*protonvpn*",
        "*surfshark*",
        "*windscribe*",
        "*mullvad*",
        "*privateinternetaccess*",
        "*Aerial.saver*",
        "com.JohnCoates.Aerial*",
        "*Fliqlo*",
        "*fliqlo*",
        "com.github.GitHubDesktop",
        "com.sublimemerge",
        "com.torusknot.SourceTreeNotMAS",
        "com.git-tower.Tower*",
        "com.gitfox.GitFox",
        "com.github.Gitify",
        "com.fork.Fork",
        "com.axosoft.gitkraken",
        "com.googlecode.iterm2",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "com.hyper.Hyper",
        "com.mizage.divvy",
        "com.fig.Fig",
        "dev.warp.Warp-Stable",
        "com.termius-dmg",
        "com.docker.docker",
        "dev.orbstack.OrbStack",
        "dev.orbstack.*",
        "dev.kdrag0n.MacVirt",
        "com.utmapp.UTM",
        "com.vmware.fusion",
        "com.parallels.desktop.*",
        "org.virtualbox.app.VirtualBox",
        "com.vagrant.*",
        "com.orbstack.OrbStack",
        "com.bjango.istatmenus*",
        "eu.exelban.Stats",
        "com.monitorcontrol.*",
        "com.bresink.system-toolkit.*",
        "com.mediaatelier.MenuMeters",
        "com.activity-indicator.app",
        "net.cindori.sensei",
        "com.macitbetter.*",
        "com.hegenberg.*",
        "com.manytricks.*",
        "com.divisiblebyzero.*",
        "com.koingdev.*",
        "com.if.Amphetamine",
        "com.lwouis.alt-tab-macos",
        "net.matthewpalmer.Vanilla",
        "com.lightheadsw.Caffeine",
        "com.contextual.Contexts",
        "com.amethyst.Amethyst",
        "com.knollsoft.Rectangle",
        "com.knollsoft.Hookshot",
        "com.surteesstudios.Bartender",
        "com.gaosun.eul",
        "com.pointum.hazeover",
        "com.runningwithcrayons.Alfred",
        "com.raycast.*",
        "com.raycast-x.*",
        "com.blacktree.Quicksilver",
        "com.stairways.keyboardmaestro.*",
        "com.manytricks.Butler",
        "com.happenapps.Quitter",
        "com.pilotmoon.scroll-reverser",
        "org.pqrs.Karabiner-Elements",
        "com.apple.Automator",
        "com.bear-writer.*",
        "com.typora.*",
        "com.ulyssesapp.*",
        "com.literatureandlatte.*",
        "com.dayoneapp.*",
        "notion.id",
        "md.obsidian",
        "com.logseq.logseq",
        "com.evernote.Evernote",
        "com.onenote.mac",
        "com.omnigroup.OmniOutliner*",
        "net.shinyfrog.bear",
        "com.goodnotes.GoodNotes",
        "com.marginnote.MarginNote*",
        "com.roamresearch.*",
        "com.reflect.ReflectApp",
        "com.inkdrop.*",
        "com.adobe.*",
        "com.avid.mediacomposer*",
        "com.bohemiancoding.*",
        "com.figma.*",
        "com.framerx.*",
        "com.zeplin.*",
        "com.invisionapp.*",
        "com.principle.*",
        "com.pixelmatorteam.*",
        "com.affinitydesigner.*",
        "com.affinityphoto.*",
        "com.affinitypublisher.*",
        "com.linearity.curve",
        "com.canva.CanvaDesktop",
        "com.maxon.cinema4d",
        "com.autodesk.*",
        "com.sketchup.*",
        "com.native-instruments.*",
        "com.fabfilter.*",
        "com.paceap.*",
        "com.izotope.*",
        "iZotope",
        "com.lasersoft-imaging.*",
        "app.cotypist.Cotypist",
        "com.tencent.xinWeChat",
        "com.tencent.qq",
        "com.alibaba.DingTalkMac",
        "com.alibaba.AliLang.osx",
        "com.alibaba.alilang3.osx.ShipIt",
        "com.alibaba.AlilangMgr.QueryNetworkInfo",
        "us.zoom.xos",
        "com.microsoft.teams*",
        "com.slack.Slack",
        "com.hnc.Discord",
        "app.legcord.Legcord",
        "org.telegram.desktop",
        "ru.keepcoder.Telegram",
        "net.whatsapp.WhatsApp",
        "com.skype.skype",
        "com.cisco.webexmeetings",
        "com.ringcentral.RingCentral",
        "com.readdle.smartemail-Mac",
        "com.airmail.*",
        "com.postbox-inc.postbox",
        "com.tinyspeck.slackmacgap",
        "com.omnigroup.OmniFocus*",
        "com.culturedcode.*",
        "com.todoist.*",
        "com.any.do.*",
        "com.ticktick.*",
        "com.microsoft.to-do",
        "com.trello.trello",
        "com.asana.nativeapp",
        "com.clickup.*",
        "com.monday.desktop",
        "com.airtable.airtable",
        "com.notion.id",
        "com.linear.linear",
        "com.panic.transmit*",
        "com.binarynights.ForkLift*",
        "com.noodlesoft.Hazel",
        "com.cyberduck.Cyberduck",
        "io.filezilla.FileZilla",
        "com.apple.Xcode.CloudDocuments",
        "com.synology.*",
        "com.dropbox.*",
        "com.getdropbox.*",
        "*dropbox*",
        "ws.agile.*",
        "com.backblaze.*",
        "*backblaze*",
        "com.box.desktop*",
        "*box.desktop*",
        "com.microsoft.OneDrive*",
        "com.microsoft.SyncReporter",
        "*OneDrive*",
        "com.google.GoogleDrive",
        "com.google.keystone*",
        "*GoogleDrive*",
        "com.amazon.drive",
        "com.apple.bird",
        "com.apple.CloudDocs*",
        "com.displaylink.*",
        "com.fujitsu.pfu.ScanSnap*",
        "com.citrix.*",
        "org.xquartz.*",
        "us.zoom.updater*",
        "com.DigiDNA.iMazing*",
        "com.shirtpocket.*",
        "homebrew.mxcl.*",
        "sh.brew.*",
        "org.chromium.chromoting*",
        "com.google.chrome_remote_desktop*",
        "com.teamviewer.*",
        "com.realvnc.*",
        "com.logmein.*",
        "com.anydesk.*",
        "com.cleanshot.*",
        "com.xnipapp.xnip",
        "com.reincubate.camo",
        "com.tunabellysoftware.ScreenFloat",
        "net.telestream.screenflow*",
        "com.techsmith.snagit*",
        "com.techsmith.camtasia*",
        "com.obsidianapp.screenrecorder",
        "com.kap.Kap",
        "com.getkap.*",
        "com.linebreak.CloudApp",
        "com.droplr.droplr-mac",
        "com.spotify.client",
        "com.apple.Music",
        "com.apple.podcasts",
        "com.apple.BKAgentService",
        "com.apple.iBooksX",
        "com.apple.iBooks",
        "com.blackmagic-design.*",
        "com.colliderli.iina",
        "org.videolan.vlc",
        "io.mpv",
        "tv.plex.player.desktop",
        "com.netease.163music",
        "Firefox",
        "org.mozilla.*",
        "com.crowdstrike.*",
        "com.kolide.*",
        "com.sas.*",
        "com.mathworks.*",
        "com.ibm.spss.*",
        "com.wolfram.*",
        "com.stata.*",
        "org.rstudio.*",
        "com.tableausoftware.*",
        "com.paddle.Paddle*",
        "com.quicken.*",
        "com.setapp.DesktopClient",
        "com.devmate.*",
        "org.sparkle-project.Sparkle*",
        "com.apple.*",
        "loginwindow",
        "dock",
        "systempreferences",
        "finder",
        "safari",
        "SiriEntityCache",
        "org.cups.*",
        "backgroundtaskmanagement*",
        "keychain*",
        "security*",
        "bluetooth*",
        "wifi*",
        "network*",
        "tcc",
        "notification*",
        "accessibility*",
        "universalaccess*",
        "HIToolbox*",
        "*inputmethod*",
        "*InputMethod*",
        "textinput*",
        "TextInput*",
        "keyboard*",
        "Keyboard*",
        "inputsource*",
        "InputSource*",
        "keylayout*",
        "KeyLayout*",
        "GlobalPreferences",
        ".GlobalPreferences",
        "org.pqrs.Karabiner*",
        "com.microsoft.*",
        "com.visualstudio.*",
        "com.clash.app",
        "com.nssurge.*",
        "com.v2ray.*",
        "Surge*",
        "Shadowrocket*",
        "Quantumult*",
        "com.docker.*",
        "com.getpostman.*",
        "com.insomnia.*",
    ]

    static let system = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.Safari",
        "com.apple.mail",
        "com.apple.systempreferences",
        "com.apple.SystemSettings",
        "com.apple.Settings*",
        "com.apple.controlcenter*",
        "com.apple.Spotlight",
        "com.apple.notificationcenterui",
        "com.apple.loginwindow",
        "com.apple.Preview",
        "com.apple.TextEdit",
        "com.apple.Notes",
        "com.apple.reminders",
        "com.apple.iCal",
        "com.apple.AddressBook",
        "com.apple.Photos",
        "com.apple.AppStore",
        "com.apple.calculator",
        "com.apple.Dictionary",
        "com.apple.ScreenSharing",
        "com.apple.ActivityMonitor",
        "com.apple.Console",
        "com.apple.DiskUtility",
        "com.apple.KeychainAccess",
        "com.apple.DigitalColorMeter",
        "com.apple.grapher",
        "com.apple.Terminal",
        "com.apple.ScriptEditor2",
        "com.apple.VoiceOverUtility",
        "com.apple.BluetoothFileExchange",
        "com.apple.print.PrinterProxy",
        "com.apple.systempreferences*",
        "com.apple.SystemProfiler",
        "com.apple.FontBook",
        "com.apple.ColorSyncUtility",
        "com.apple.audio.AudioMIDISetup",
        "com.apple.DirectoryUtility",
        "com.apple.NetworkUtility",
        "com.apple.exposelauncher",
        "com.apple.MigrateAssistant",
        "com.apple.RAIDUtility",
        "com.apple.BootCampAssistant",
        "com.apple.apps.launcher",
        "com.apple.backup.launcher",
        "com.apple.bootcampassistant",
        "com.apple.Chess",
        "com.apple.clock",
        "com.apple.FaceTime",
        "com.apple.findmy",
        "com.apple.freeform",
        "com.apple.games",
        "com.apple.GenerativePlaygroundApp",
        "com.apple.helpviewer",
        "com.apple.Home",
        "com.apple.Image_Capture",
        "com.apple.journal",
        "com.apple.Magnifier",
        "com.apple.Maps",
        "com.apple.mobilephone",
        "com.apple.MobileSMS",
        "com.apple.news",
        "com.apple.Passwords",
        "com.apple.PhotoBooth",
        "com.apple.printcenter",
        "com.apple.QuickTimePlayerX",
        "com.apple.ScreenContinuity",
        "com.apple.screenshot.launcher",
        "com.apple.shortcuts",
        "com.apple.siri.launcher",
        "com.apple.Stickies",
        "com.apple.stocks",
        "com.apple.TV",
        "com.apple.VoiceMemos",
        "com.apple.weather",
        "com.apple.SecurityAgent",
        "com.apple.CoreServices*",
        "com.apple.SystemUIServer",
        "com.apple.backgroundtaskmanagement*",
        "com.apple.loginitems*",
        "com.apple.sharedfilelist*",
        "com.apple.sfl*",
        "com.apple.coreservices*",
        "com.apple.metadata*",
        "com.apple.MobileSoftwareUpdate*",
        "com.apple.SoftwareUpdate*",
        "com.apple.installer*",
        "com.apple.frameworks*",
        "com.apple.security*",
        "com.apple.keychain*",
        "com.apple.trustd*",
        "com.apple.securityd*",
        "com.apple.cloudd*",
        "com.apple.iCloud*",
        "com.apple.WiFi*",
        "com.apple.airport*",
        "com.apple.Bluetooth*",
        "com.apple.inputmethod.*",
        "com.apple.inputsource*",
        "com.apple.TextInput*",
        "com.apple.CharacterPicker*",
        "com.apple.PressAndHold*",
        "loginwindow",
        "dock",
        "systempreferences",
        "finder",
        "safari",
        "backgroundtaskmanagementagent",
        "keychain*",
        "security*",
        "bluetooth*",
        "wifi*",
        "network*",
        "tcc",
        "notification*",
        "accessibility*",
        "universalaccess*",
        "HIToolbox*",
        "textinput*",
        "TextInput*",
        "keyboard*",
        "Keyboard*",
        "inputsource*",
        "InputSource*",
        "keylayout*",
        "KeyLayout*",
        "GlobalPreferences",
        ".GlobalPreferences",
    ]

    static let endpoint = [
        "com.crowdstrike.",
        "com.sentinelone.",
        "com.sentinel-labs.",
        "com.eset.",
        "com.jamf.",
        "com.jamfsoftware.",
        "com.paloaltonetworks.",
        "com.cisco.anyconnect",
        "com.cisco.secureclient",
        "com.alibaba.security.",
    ]

    static let critical = [
        "/",
        "/bin",
        "/bin/*",
        "/dev",
        "/dev/*",
        "/sbin",
        "/sbin/*",
        "/usr",
        "/usr/*",
        "/system",
        "/system/*",
        "/library",
        "/library/apple",
        "/library/apple/*",
        "/library/application support",
        "/library/extensions",
        "/library/extensions/*",
        "/library/keychains",
        "/library/keychains/*",
        "/applications",
        "/applications/finder.app",
        "/applications/finder.app/*",
        "/applications/safari.app",
        "/applications/safari.app/*",
        "/volumes",
        "/opt",
        "/opt/homebrew",
        "/users",
        "/users/shared",
        "/users/guest",
        "/users/guest/*",
        "/private",
        "/private/tmp",
        "/etc",
        "/etc/*",
        "/private/etc",
        "/private/etc/*",
        "/var",
        "/var/db",
        "/var/db/*",
        "/var/audit",
        "/var/audit/*",
        "/var/root",
        "/private/var",
        "/private/var/tmp",
        "/private/var/folders",
        "/private/var/db",
        "/private/var/db/*",
        "/private/var/audit",
        "/private/var/audit/*",
        "/private/var/root",
    ]

    static let home = [
        "/.prometheus/data",
        "/.prometheus/data/*",
        "/.jupyter/runtime",
        "/.jupyter/runtime/*",
        "/.yarn/berry/cache",
        "/.yarn/berry/cache/*",
        "/.gitconfig.lock",
        "/.gitconfig.bak*",
        "/.config/fish/fish_history.bak*",
        "/.bash_history.bak*",
        "/.zsh_history.bak*",
        "/.claude",
    ]

    static let paths = [
        "*/.ssh",
        "*/.ssh/*",
        "*/.gnupg",
        "*/.gnupg/*",
        "*/.aws",
        "*/.aws/*",
        "*/local extension settings",
        "*/local extension settings/*",
        "*/sync extension settings",
        "*/sync extension settings/*",
        "*/managed extension settings",
        "*/managed extension settings/*",
        "*/extension state",
        "*/extension state/*",
        "*/extension rules",
        "*/extension rules/*",
        "*/extension scripts",
        "*/extension scripts/*",
        "*/service worker/scriptcache",
        "*/service worker/scriptcache/*",
        "*/service worker/database",
        "*/service worker/database/*",
        "*systemsettings*",
        "*systempreferences*",
        "*controlcenter*",
        "*com.apple.settings*",
        "*com.apple.notes*",
        "*com.apple.systempreferences.cache*",
        "*com.apple.settings.cache*",
        "*com.apple.controlcenter.cache*",
        "*com.apple.finder.cache*",
        "*com.apple.dock.cache*",
        "*/library/containers/com.apple.settings*",
        "*/library/containers/com.apple.systemsettings*",
        "*/library/containers/com.apple.controlcenter*",
        "*/library/group containers/com.apple.systempreferences*",
        "*/library/group containers/com.apple.settings*",
        "*/library/group containers/*dev.orbstack",
        "*/library/group containers/*dev.orbstack/*",
        "*/.orbstack",
        "*/.orbstack/*",
        "*/com.apple.sharedfilelist/*com.apple.settings*",
        "*/com.apple.sharedfilelist/*com.apple.systemsettings*",
        "*/com.apple.sharedfilelist/*systempreferences*",
        "*com.apple.systemsettings*",
        "*com.apple.controlcenter*",
        "*com.apple.finder*",
        "*com.apple.dock*",
        "*/library/containers/com.apple.mediaanalysisd",
        "*/library/containers/com.apple.mediaanalysisd/*",
        "*com.apple.visualintelligence*",
        "*/library/caches/sirientitycache",
        "*/library/caches/sirientitycache/*",
        "*/library/suggestions",
        "*/library/suggestions/*",
        "*/library/preferences/com.apple.dock.plist",
        "*/library/preferences/com.apple.finder.plist",
        "*/library/logs/mole",
        "*/library/logs/mole/*",
        "*/library/application support/codex/crashpad/pending/*/*",
        "*/library/application support/codex",
        "*/library/application support/codex/*",
        "*/library/logs/com.openai.codex",
        "*/library/logs/com.openai.codex/*",
        "*/.codex/sessions",
        "*/.codex/sessions/*",
        "*/.codex/auth.json",
        "*/.codex/history.jsonl",
        "*/.codex/state_*.sqlite",
        "*/.codex/logs_*.sqlite",
        "*/.codex/session_index.jsonl",
        "*/.codex/cache/session_index.jsonl",
        "*/.codex/cache/codex_app_directory",
        "*/.codex/cache/codex_app_directory/*",
        "*/.claude/projects",
        "*/.claude/projects/*",
        "*/.claude/file-history",
        "*/.claude/file-history/*",
        "*/.claude/history.jsonl",
        "*/.claude/plans",
        "*/.claude/plans/*",
        "*/.claude/tasks",
        "*/.claude/tasks/*",
        "*/.claude/plugins",
        "*/.claude/plugins/*",
        "*/.claude/skills",
        "*/.claude/skills/*",
        "*/.claude/backups",
        "*/.claude/backups/*",
        "*/.claude/paste-cache",
        "*/.claude/paste-cache/*",
        "*/.codex/archived_sessions",
        "*/.codex/archived_sessions/*",
        "*/.codex/sqlite",
        "*/.codex/sqlite/*",
        "*/.codex/memories",
        "*/.codex/memories/*",
        "*/.codex/attachments",
        "*/.codex/attachments/*",
        "*/.codex/generated_images",
        "*/.codex/generated_images/*",
        "*/.codex/computer-use",
        "*/.codex/computer-use/*",
        "*/.codex/plugins",
        "*/.codex/plugins/*",
        "*/.grok/sessions",
        "*/.grok/sessions/*",
        "*/.gemini/antigravity",
        "*/.gemini/antigravity/*",
        "*/.gemini/tmp",
        "*/.gemini/tmp/*",
        "*/byhost/com.apple.bluetooth.*",
        "*/byhost/com.apple.wifi.*",
        "*/library/preferences/com.apple.networkextension*.plist",
        "*/library/mobile documents*",
        "*/mobile documents*",
        "*/library/accounts",
        "*/library/accounts/*",
        "*/library/keychains",
        "*/library/keychains/*",
        "*/library/mail",
        "*/library/mail/*",
        "*/library/calendars",
        "*/library/calendars/*",
        "*/library/contacts",
        "*/library/contacts/*",
        "/library/audio/plug-ins/components",
        "/library/audio/plug-ins/components/*",
        "/library/audio/plug-ins/vst",
        "/library/audio/plug-ins/vst/*",
        "/library/audio/plug-ins/vst3",
        "/library/audio/plug-ins/vst3/*",
        "/library/application support/izotope",
        "/library/application support/izotope/*",
        "*/library/application support/izotope",
        "*/library/application support/izotope/*",
        "/library/application support/lasersoft imaging",
        "/library/application support/lasersoft imaging/*",
        "*/library/preferences/com.native-instruments*",
        "*/library/preferences/com.avid.mediacomposer*.plist",
        "*/library/preferences/com.fabfilter.*.[0-9].plist",
        "*/library/preferences/com.fabfilter.*.[0-9][0-9].plist",
        "*/library/preferences/com.paceap.*.plist",
        "*/library/caches/camoufox",
        "*/library/caches/camoufox/*",
        "*/library/caches/cypress",
        "*/library/caches/cypress/*",
        "*/.cache/puppeteer",
        "*/.cache/puppeteer/*",
        "*/library/caches/coursier",
        "*/library/caches/coursier/*",
        "*/library/caches/cua-driver",
        "*/library/caches/cua-driver/*",
        "*/library/caches/org.zellij-contributors.zellij",
        "*/library/caches/org.zellij-contributors.zellij/*",
        "*/library/caches/docker-secrets-engine",
        "*/library/caches/docker-secrets-engine/*",
        "*/library/caches/app.cotypist.cotypist",
        "*/library/caches/app.cotypist.cotypist/*",
        "*/library/caches/com.displaylink.displaylinkuseragent",
        "*/library/caches/com.displaylink.displaylinkuseragent/*",
        "*/library/caches/com.lasersoft-imaging.silverfast9",
        "*/library/caches/com.lasersoft-imaging.silverfast9/*",
        "*/library/caches/com.lasersoft-imaging.silverfast-9-installer",
        "*/library/caches/com.lasersoft-imaging.silverfast-9-installer/*",
        "*/library/caches/adobe *",
        "*/library/caches/* adobe*",
        "*/library/caches/com.apple.containermanagerd",
        "*/library/caches/com.apple.containermanagerd/*",
        "*/library/caches/com.apple.homed",
        "*/library/caches/com.apple.homed/*",
        "*/library/caches/com.apple.ap.adprivacyd",
        "*/library/caches/com.apple.ap.adprivacyd/*",
        "*/library/caches/familycircle",
        "*/library/caches/familycircle/*",
        "*/library/caches/com.apple.homekit",
        "*/library/caches/com.apple.homekit/*",
        "*/library/caches/com.apple.workflowkit.backgroundshortcutrunner.shortcutssandboxcache",
        "*/library/caches/com.apple.workflowkit.backgroundshortcutrunner.shortcutssandboxcache/*",
        "*/library/caches/com.apple.siriactionsd.shortcutssandboxcache",
        "*/library/caches/com.apple.siriactionsd.shortcutssandboxcache/*",
        "*/library/caches/gippseudonymousid",
        "*/library/caches/gippseudonymousid/*",
        "*/library/caches/cctclearcutlogger",
        "*/library/caches/cctclearcutlogger/*",
        "*/library/application support/com.apple.idleassetsd",
        "*/library/application support/com.apple.idleassetsd/*",
        "*/library/application support/com.apple.wallpaper",
        "*/library/application support/com.apple.wallpaper/*",
        "*com.apple.coreaudio*",
        "*com.apple.audio.*",
        "*coreaudiod*",
    ]

    static let workers = [
        "capcut.com",
        "photopea.com",
        "pixlr.com",
        "docs.google.com",
        "sheets.google.com",
        "slides.google.com",
        "drive.google.com",
        "mail.google.com",
        "github.com",
        "gitlab.com",
        "codepen.io",
        "codesandbox.io",
        "replit.com",
        "stackblitz.com",
        "notion.so",
        "figma.com",
        "linear.app",
        "excalidraw.com",
    ]

}

private func matchesAny(_ value: String, _ patterns: [String]) -> Bool {
    value.withCString { text in patterns.contains { fnmatch($0, text, 0) == 0 } }
}

private func normalizedCleanPath(_ raw: String) -> String {
    guard raw.contains("//") || raw.contains("/.") || (raw.count > 1 && raw.hasSuffix("/")) else { return raw }
    return (raw.hasPrefix("/") ? "/" : "") + raw.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
}

final class CleanScanIssues: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Set<CleanScanIssue>()
    var values: Set<CleanScanIssue> { lock.withLock { storage } }
    func insert(_ issue: CleanScanIssue) { _ = lock.withLock { storage.insert(issue) } }
}

public struct CleanScanContext: Sendable {
    let issues = CleanScanIssues()
    let inventoryComplete: Bool
    private let spotlightSlots = DispatchSemaphore(value: 4)

    func spotlight(_ args: [String], seconds: Double) -> Data? {
        spotlightSlots.wait()
        defer { spotlightSlots.signal() }
        return CleanDisk.run("/usr/bin/mdfind", args, until: CleanDisk.now + seconds, home: home)
    }

    func unreadable(_ path: String, error: Int32 = 0) {
        guard CleanDisk.local(path, S_IFDIR) != nil else { return }
        if !hasFullDiskAccess {
            if error == EPERM { return }
            let protected = ["Library/Containers", "Library/Group Containers", "Library/Mail",
                             "Library/Messages", "Library/Safari", ".Trash"]
            if protected.contains(where: { path == home + "/" + $0 || path.hasPrefix(home + "/" + $0 + "/") }) { return }
        }
        issues.insert(.unreadable)
    }

    func entries(_ path: String) -> [DarwinDirEntry] {
        listingCache.entries(in: path) { error in unreadable(path, error: error) }
    }

    public let home: String
    public let whitelist: MoleWhitelist.Rules
    public let processes: ProcessSnapshot
    public let installedBundleIDs: Set<String>
    public let listingCache: DarwinRootListingCache
    public let hasFullDiskAccess: Bool
    public let darwinUserCacheDir: String?
    private let processLines: [String]
    private let commandNames: Set<String>
    private let processTable: String
    private let handles = OpenCacheFiles()
    static let protectedWorkerDomains = MoleProtectionPatterns.workers

    public init(home: String = NSHomeDirectory(), whitelist: MoleWhitelist.Rules? = nil,
                processes: ProcessSnapshot? = nil, installedBundleIDs: Set<String>? = nil,
                listingCache: DarwinRootListingCache = .shared, hasFullDiskAccess: Bool? = nil) {
        let root = normalizedCleanPath(home)
        self.home = root
        self.whitelist = whitelist ?? MoleWhitelist.loadRules(home: root)
        let snapshot = processes ?? ProcessSnapshot.capture()
        self.processes = snapshot
        self.inventoryComplete = installedBundleIDs != nil
        self.installedBundleIDs = installedBundleIDs ?? []
        self.listingCache = listingCache
        self.hasFullDiskAccess = hasFullDiskAccess ?? ["Safari/LocalStorage", "Mail/V10", "Messages/chat.db"].contains {
            access(root + "/Library/" + $0, R_OK) == 0
        }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        darwinUserCacheDir = length > 1 && length <= buffer.count
            ? normalizedCleanPath(String(decoding: buffer.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)) : nil
        processLines = snapshot.entries.map { "\($0.commandName) \($0.executablePath) \($0.arguments)".lowercased() }
        processTable = processLines.joined(separator: "\n")
        commandNames = Set(snapshot.entries.flatMap { [$0.commandName.lowercased(), ($0.executablePath as NSString).lastPathComponent.lowercased()] })
        if !snapshot.complete { issues.insert(.processState) }
    }

    public func normalizePath(_ raw: String) -> String { normalizedCleanPath(raw) }

    public func isCriticalSystemComponent(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return ["backgroundtaskmanagement", "loginitems", "settings", "preferences", "controlcenter",
                "biometrickit", "sfl", "tcc"].contains { id.contains($0) }
    }

    private static let literalData = Set(MoleProtectionPatterns.data.filter { !$0.contains("*") })
    private static let globs = Dictionary(grouping: MoleProtectionPatterns.data.filter { $0.contains("*") }) {
        String($0.prefix(1))
    }

    public func shouldProtectData(_ bundleID: String) -> Bool {
        if Self.literalData.contains(bundleID) { return true }
        return matchesAny(bundleID, Self.globs["*"] ?? []) ||
            matchesAny(bundleID, Self.globs[String(bundleID.prefix(1))] ?? [])
    }

    private static let nonCodexPaths = MoleProtectionPatterns.paths.filter {
        !$0.hasPrefix("*/library/application support/codex")
    }

    private func criticalSystemPath(_ lower: String) -> Bool {
        if ["/network", "/cores", "/home", "/net", "/tmp"].contains(lower) { return true }
        if lower.hasPrefix("/users/") && !lower.dropFirst(7).contains("/") { return true }
        return !lower.hasPrefix("/usr/local/") && !lower.hasPrefix("/opt/homebrew/") &&
            matchesAny(lower, MoleProtectionPatterns.critical)
    }

    public func shouldProtectPath(_ path: String) -> Bool {
        let p = normalizePath(path)
        let lower = p.lowercased()
        if criticalSystemPath(lower) { return true }
        let root = home.lowercased()
        if lower.hasPrefix(root + "/") {
            let relative = String(lower.dropFirst(root.count))
            if ["/.cache", "/.config", "/.local", "/.local/bin", "/.local/lib", "/.local/share", "/.local/state",
                "/library/unity", "/library/application support/epic"].contains(relative) ||
                matchesAny(relative, MoleProtectionPatterns.home) { return true }
        }
        if lower.hasPrefix("/private/var/folders/") || lower.hasPrefix("/var/folders/") {
            if MoleProtectionPatterns.endpoint.contains(where: { lower.contains($0) }) ||
                matchesAny(lower, ["/private/var/folders/*/c/com.native-instruments*",
                                   "/private/var/folders/*/c/com.avid.mediacomposer*",
                                   "/private/var/folders/*/c/com.paceap.eden.iloklicensemanager*"]) { return true }
        }
        var containerCache = false
        for marker in ["/Library/Containers/", "/Library/Group Containers/"] {
            guard let range = p.range(of: marker, options: .caseInsensitive),
                  let id = p[range.upperBound...].split(separator: "/").first else { continue }
            let wechat = home + "/Library/Containers/com.tencent.xinWeChat/Data/"
            containerCache = p.contains("/Data/Library/Caches/") || p.contains("/Data/tmp/") ||
                p.hasPrefix(wechat + "Documents/app_data/log/") || p.hasPrefix(wechat + ".wxapplet/WMPF/")
            let profiles = wechat + "Documents/app_data/radium/web/profiles/"
            if p.hasPrefix(profiles) {
                let tail = p.dropFirst(profiles.count).split(separator: "/", maxSplits: 1)
                if tail.count == 2 && matchesAny(String(tail[1]), ["Cache/?*", "Service Worker/CacheStorage/?*"]) {
                    containerCache = true
                }
            }
            if !containerCache && shouldProtectData(String(id)) { return true }
            break
        }

        let caches = home + "/Library/Caches/"
        var rebuildable = false
        if p.hasPrefix(caches) {
            let parts = p.dropFirst(caches.count).split(separator: "/")
            if parts.count >= 4 && parts[0] == "Codex" {
                let partition = parts.count >= 6 && parts[1] == "Default" && parts[2] == "Partitions"
                rebuildable = (parts[1] == "Default" || parts[1] == "codex-browser-app") &&
                    ["Cache", "Code Cache"].contains(String(parts[partition ? 4 : 2]))
            } else if parts.count >= 5 && parts[0] == "ms-playwright-mcp" && parts[1].hasPrefix("mcp-") && parts[2] == "Default" {
                rebuildable = ["Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache"].contains(String(parts[3]))
            }
        }
        if lower.contains("/library/caches/ms-playwright") && !rebuildable { return true }
        let pending = "/library/application support/codex/crashpad/pending/"
        let pendingLeaf = lower.range(of: pending).map { !lower[$0.upperBound...].contains("/") } ?? false
        if matchesAny(lower, MoleProtectionPatterns.paths) {
            if !pendingLeaf { return true }
            // Only the Codex arm is bypassed by a direct pending crash report.
            if matchesAny(lower, Self.nonCodexPaths) { return true }
        }
        if containerCache || rebuildable { return false }
        return (!p.hasPrefix("/") && matchesAny(p, MoleProtectionPatterns.system)) || shouldProtectData(p) ||
            shouldProtectData((p as NSString).lastPathComponent)
    }

    public func holdsCompiledModelCache(_ path: String) -> Bool {
        let p = normalizePath(path)
        let name = "/com.apple.e5rt.e5bundlecache"
        var info = stat()
        return p.hasSuffix(name) || (!p.isEmpty && stat(p + name, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR)
    }

    public func userSinkRefusesOnOwnership(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && refuses(path, info)
    }

    private func refuses(_ path: String, _ info: stat) -> Bool {
        guard geteuid() != 0, info.st_uid != geteuid(), info.st_mode & S_IFMT != S_IFLNK else { return false }
        let parent = (path as NSString).deletingLastPathComponent
        var dir = stat()
        return stat(parent, &dir) != 0 || dir.st_mode & S_IFMT != S_IFDIR || dir.st_mode & S_ISVTX != 0 ||
            access(parent, W_OK) != 0 || (info.st_mode & S_IFMT == S_IFDIR && access(path, W_OK) != 0)
    }

    public func isExcludedFromUserClean(_ path: String) -> Bool {
        let p = normalizePath(path)
        let lower = p.lowercased()
        guard p.hasPrefix("/"), !p.split(separator: "/").contains(".."),
              p.rangeOfCharacter(from: .controlCharacters) == nil, lower != home.lowercased() else { return true }
        return shouldProtectPath(p) || whitelist.protects(p) || holdsCompiledModelCache(p) || userSinkRefusesOnOwnership(p)
    }

    public func isProcessRunning(exactCommand: String) -> Bool {
        !processes.complete || !exactCommand.isEmpty && commandNames.contains(exactCommand.lowercased())
    }

    public func isProcessRunning(substring: String) -> Bool {
        !processes.complete || !substring.isEmpty && processTable.contains(substring.lowercased())
    }

    public func isSingletonRootInUse(_ dir: String) -> Bool {
        guard processes.complete else { return true }
        let lock = dir + "/SingletonLock"
        var info = stat()
        guard lstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else {
            let flag = "--user-data-dir=" + dir
            return (access(dir + "/Code Cache", F_OK) == 0 || access(dir + "/GPUCache", F_OK) == 0) &&
                processes.entries.contains { $0.arguments.hasSuffix(flag) || $0.arguments.contains(flag + " --") }
        }
        guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: lock),
              let token = link.split(separator: "-", omittingEmptySubsequences: false).last,
              let pid = Int32(token), pid > 0 else { return true }
        return kill(pid, 0) == 0 || errno == EPERM || processes.entries.contains { $0.pid == pid }
    }

    private func mirroredLock(_ path: String, depth: Int) -> Bool {
        let mirror = home + "/Library/Application Support/" + path.dropFirst((home + "/Library/Caches/").count)
        guard access(mirror, F_OK) == 0 else { return false }
        if isSingletonRootInUse(mirror) { return true }
        return depth < 2 && entries(path).contains {
            $0.isDirectory && !$0.isSymlink && !$0.name.hasPrefix(".") && mirroredLock($0.path, depth: depth + 1)
        }
    }

    func cacheHandleInUse(_ path: String) -> Bool {
        !processes.complete || handles.inUse(path, home: home, processes: processes)
    }

    private func tableContains(_ token: String) -> Bool {
        processTable.withCString { table in strstr(table, token) != nil }
    }

    private func ownerRunning(_ owner: String) -> Bool {
        let id = owner.lowercased()
        if !processes.complete || tableContains(id) { return true }
        let parts = id.components(separatedBy: ".")
        guard let leaf = parts.last, leaf.count >= 4, tableContains(leaf) else { return false }
        let vendors = parts.dropLast().filter { $0.count >= 4 }
        guard !vendors.isEmpty else { return false }
        func word(_ token: String, in line: String) -> Bool {
            let pattern = "(^|[^a-z0-9])" + NSRegularExpression.escapedPattern(for: token) + "([^a-z0-9]|$)"
            return line.range(of: pattern, options: .regularExpression) != nil
        }
        for (index, line) in processLines.enumerated() where line.contains(leaf) {
            guard word(leaf, in: line), vendors.contains(where: { word($0, in: line) }) else { continue }
            let exe = processes.entries[index].executablePath
            if (exe.hasPrefix("/Applications/") || exe.hasPrefix(home + "/Applications/")),
               let end = exe.range(of: ".app/")?.upperBound,
               let app = Bundle(path: String(exe[..<end]))?.bundleIdentifier?.lowercased(),
               id != app, !app.hasPrefix(id + "."), !id.hasPrefix(app + "."),
               !exe.lowercased().hasSuffix("/" + leaf), !line.contains("/" + leaf + " ") { continue }
            return true
        }
        return false
    }

    public func runningBlocker(forUserCachePath path: String) -> String? {
        let prefix = home + "/Library/"
        guard path.hasPrefix(prefix) else { return nil }
        let parts = path.dropFirst(prefix.count).split(separator: "/", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let owner = String(parts[1])
        let rest = parts.count > 2 ? String(parts[2]) + "/" : ""
        switch parts[0] {
        case "Caches":
            if !owner.contains(".") {
                return mirroredLock(prefix + "Caches/" + owner, depth: 0) ? displayName(owner) : nil
            }
        case "Containers" where rest.hasPrefix("Data/Library/Caches/"): break
        case "Group Containers" where rest.hasPrefix("Caches/") || rest.hasPrefix("Library/Caches/"): break
        default: return nil
        }
        guard owner.contains("."), !owner.hasPrefix("."), !owner.contains("|"), ownerRunning(owner) else { return nil }
        return displayName(owner)
    }

    private func displayName(_ owner: String) -> String {
        let key = owner.lowercased()
        for (pattern, name) in [
            ("*feishu*|*lark*", "飞书"), ("*wechat*", "微信"), ("*wecom*|*weworkmac*", "企业微信"),
            ("slack|*.slack*", "Slack"), ("discord|*.discord*", "Discord"), ("teams|*microsoft*teams*", "Teams"),
            ("ardia|com.ardia.browser", "Ardia"), ("company.thebrowser.browser|arc", "Arc"),
            ("company.thebrowser.dia|dia", "Dia"), ("*.dove|dove", "Dove"), ("*.zed|zed", "Zed"),
            ("*chrome*", "Chrome"), ("*edge*", "Edge"), ("*brave*", "Brave"), ("*firefox*", "Firefox"),
            ("*browseros*", "BrowserOS"), ("*vscode*|*visual*studio*code*", "VS Code"),
            ("*nowledge*mem*", "Nowledge Mem"), ("*browserclaw*", "BrowserClaw"), ("*cursor*", "Cursor"),
            ("*obsidian*", "Obsidian"), ("*notion*", "Notion"), ("*figma*", "Figma"),
            ("*simulator*", "Simulator"), ("*xcode*", "Xcode"), ("*claude*", "Claude"), ("*codex*", "Codex")
        ] where matchesAny(key, pattern.components(separatedBy: "|")) { return name }
        return owner.components(separatedBy: ".").last ?? owner
    }

    public func makeCandidateRecord(path: String, section: String, sizeKB: Int64? = nil) -> RawCleanRecord? {
        let p = normalizePath(path)
        var info = stat()
        guard lstat(p, &info) == 0, !isExcludedFromUserClean(p) else { return nil }
        return RawCleanRecord(identity: "inode:\(info.st_dev):\(info.st_ino)", sizeKB: sizeKB ?? 0,
                              count: 1, sizeKnown: sizeKB != nil, section: section, path: p,
                              blockingApp: nil, needsSizing: sizeKB == nil)
    }

    public func makeRunningRecord(path: String, section: String, appName: String) -> RawCleanRecord? {
        let p = normalizePath(path)
        let parent = (p as NSString).deletingLastPathComponent
        var info = stat()
        guard !appName.isEmpty, (section + appName).rangeOfCharacter(from: .controlCharacters) == nil,
              lstat(p, &info) == 0, info.st_mode & S_IFMT != S_IFLNK, access(p, R_OK) == 0,
              access(parent, W_OK) == 0, !isExcludedFromUserClean(p),
              let physical = realpath(parent, nil) else { return nil }
        defer { free(physical) }
        guard String(cString: physical) == parent else { return nil }
        return RawCleanRecord(identity: "running:\(appName)", sizeKB: 0, count: 1, sizeKnown: false,
                              section: section, path: p, blockingApp: appName, needsSizing: true)
    }
}

// Share one lazy libproc snapshot between the four passes. Store ancestors too,
// so a container subtree probe takes one lookup regardless of its item count.
private final class OpenCacheFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String>?
    private var complete = false

    func inUse(_ path: String, home: String, processes: ProcessSnapshot) -> Bool {
        lock.withLock {
            if paths == nil {
                let result = snapshot(home, processes)
                paths = result.paths
                complete = result.visible
            }
            return !complete || paths?.contains(path) == true
        }
    }

    private func snapshot(_ home: String, _ processes: ProcessSnapshot) -> (paths: Set<String>, visible: Bool) {
        var paths = Set<String>()
        var visible = false
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
        var vnode = vnode_fdinfowithpath()
        let prefix = Array((home + "/").utf8)
        for process in processes.entries where process.pid > 0 {
            let count = proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard count > 0 else { continue }
            if Int(count) >= descriptors.count * stride {
                descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(count) / stride + 64)
            }
            let bytes = descriptors.withUnsafeMutableBytes {
                proc_pidinfo(process.pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
            }
            guard bytes > 0 else { continue }
            if process.pid == 1 { visible = true }
            for fd in descriptors.prefix(Int(bytes) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(process.pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size else { continue }
                withUnsafeBytes(of: vnode.pvip.vip_path) { raw in
                    guard raw.starts(with: prefix) else { return }
                    var path = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
                    while path != home && path.count > home.count && paths.insert(path).inserted {
                        path = (path as NSString).deletingLastPathComponent
                    }
                }
            }
        }
        return (paths, visible)
    }
}
