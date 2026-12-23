// Content and data for the bilingual ETAF sponsor page.
// src/components/Sponsor.astro renders it; src/pages/sponsor.astro and
// src/pages/zh-cn/sponsor.astro pick the language.

export const AFDIAN_URL = 'https://afdian.com/a/emacs-taf';

// Add named monthly supporters here (opt-in only; anonymous supporters are
// never listed).  Each item: { name: string, href?: string, tier: 'supporter' | 'patron' }
export const sponsors = [];

const copy = {
  en: {
    lang: 'en',
    base: '/',
    pagePath: '/sponsor/',
    other: { label: '简体中文', href: '/zh-cn/sponsor/' },
    title: 'Sponsor ETAF',
    description: 'Support ongoing development, hosting and multi-platform maintenance of ETAF, the Emacs Text Application Framework.',
    eyebrow: 'Sponsor · Open Source',
    headline: 'Keep ETAF independent and sustainable',
    lead: 'ETAF and its entire package ecosystem are free software under GPL-3.0-or-later. Sponsorship covers hosting, builds and sustained maintenance across macOS, Linux and Windows.',
    primaryCta: { label: 'Sponsor on Afdian', href: AFDIAN_URL },
    secondaryCta: { label: 'Browse on GitHub', href: 'https://github.com/emacs-taf/emacs-taf' },
    channelNote: 'Currently accepting sponsorships via Afdian (WeChat Pay & Alipay). International channels will follow once available.',
    asideEyebrow: 'Open Source Pledge',
    asideTitle: 'Emacs 29.1+ · GPL-3.0',
    asideDetail: 'Every framework package, extension, application and game in ETAF stays 100% free software with zero paywalls.',
    tiersEyebrow: 'Membership Tiers',
    tiersHeading: 'Ways to support',
    tiers: [
      {
        name: 'Coffee',
        price: '¥15',
        cadence: '/ month',
        summary: 'A small recurring thank-you that keeps daily maintenance and bug fixes moving.',
      },
      {
        name: 'Supporter',
        price: '¥30',
        cadence: '/ month',
        summary: 'Optional credit with your name and link on this page and the repository README.',
      },
      {
        name: 'Patron',
        price: '¥50',
        cadence: '/ month',
        summary: 'Featured acknowledgment on this page (personal or studio link) and open roadmap conversation.',
      },
    ],
    tierCta: 'Choose on Afdian',
    oneTimePrefix: 'Prefer a one-time contribution? Choose ',
    oneTimeLink: 'any custom amount on Afdian',
    oneTimeSuffix: ' with no recurring commitment.',
    principlesEyebrow: 'Transparency',
    whereTitle: 'Where sponsorship goes',
    whereItems: [
      'Domain, static hosting and global CDN for etaf.top, the ELPA archive and prebuilt native modules.',
      'Continuous testing and maintenance across Emacs 29.1+ on macOS, Linux and Windows.',
      'Long-term work on core layout, incremental rendering, documentation and ecosystem applications.',
    ],
    boundsTitle: 'What never changes',
    boundsItems: [
      'Every framework package, extension and application remains 100% open source with no paywalled features.',
      'Sponsorship is a thank-you, not a service contract — no paid issue priority or custom feature SLAs.',
      'Zero in-Emacs nag screens, startup banners or donation prompts inside any ETAF package.',
    ],
    acksEyebrow: 'Acknowledgments',
    acksHeading: 'Sponsors',
    acksEmpty: 'Monthly supporters who opt in to public credit appear here. Anonymous contributions are always respected.',
    tierLabel: { patron: 'Patron', supporter: 'Supporter' },
    nav: {
      home: 'Home',
      manual: 'Manual',
      packages: 'Packages',
      native: 'Native',
      media: 'Media',
      sponsor: 'Sponsor',
    },
    contact: {
      github: 'https://github.com/emacs-taf',
      telegram: { label: 'Telegram group', href: 'https://t.me/+4X48uOJC0KBkOWY1' },
      archive: '/packages/',
      native: '/native/',
      media: '/media/',
    },
    theme: 'Switch color theme',
  },
  zh: {
    lang: 'zh-CN',
    base: '/zh-cn/',
    pagePath: '/zh-cn/sponsor/',
    other: { label: 'English', href: '/sponsor/' },
    title: '赞助支持 ETAF',
    description: '支持 ETAF（Emacs 文本应用框架）的官网与包归档托管、跨平台维护和生态持续演进。',
    eyebrow: '赞助支持 · 开源维护',
    headline: '支持 ETAF 长期维护',
    lead: 'ETAF 与全部生态包均以 GPL-3.0-or-later 开源。你的赞助用于分担域名服务器、原生模块分发与三端持续维护。',
    primaryCta: { label: '前往爱发电支持', href: AFDIAN_URL },
    secondaryCta: { label: '查看 GitHub 主仓', href: 'https://github.com/emacs-taf/emacs-taf' },
    channelNote: '当前开放爱发电通道（支持微信支付与支付宝），支持按月订阅或自选金额单次发电。',
    asideEyebrow: '开源承诺',
    asideTitle: 'Emacs 29.1+ · GPL-3.0',
    asideDetail: 'ETAF 生态的全部框架、扩展、应用与游戏永久完全开源，无功能付费墙，也绝不在 Emacs 内插催捐弹窗。',
    tiersEyebrow: '赞助方案',
    tiersHeading: '支持方式',
    tiers: [
      {
        name: '请喝一杯咖啡',
        price: '¥15',
        cadence: '/ 月',
        summary: '纯心意支持 ETAF 生态日常更新、修复与文档完善。',
      },
      {
        name: '月度支持者',
        price: '¥30',
        cadence: '/ 月',
        summary: '列入本页与仓库 README 鸣谢名单，支持匿名或附带你的主页链接。',
      },
      {
        name: '生态赞助人',
        price: '¥50',
        cadence: '/ 月',
        summary: '本页独立鸣谢展示（个人或品牌外链），欢迎一起交流 ETAF 生态演进方向。',
      },
    ],
    tierCta: '在爱发电选择',
    oneTimePrefix: '只想单次随心支持？可以在爱发电选择 ',
    oneTimeLink: '自选金额发电',
    oneTimeSuffix: '，无需按月续费。',
    principlesEyebrow: '透明约定',
    whereTitle: '赞助去向',
    whereItems: [
      'etaf.top 官网、ELPA 包归档源、媒体库与预编译原生模块的域名和服务器费用。',
      'macOS、Linux、Windows 三端在 Emacs 29.1+ 下的持续适配、测试与发版维护。',
      '核心布局排版、增量渲染、参考手册与生态应用的长期投入。',
    ],
    boundsTitle: '明确边界',
    boundsItems: [
      '全部框架、扩展与应用永久开源，绝不设功能付费墙。',
      '赞助出于认可而非外包合同，不以赞助换取特定排期或定制开发承诺。',
      '绝不在 Emacs 启动、安装或任何 ETAF 包界面里插入催捐弹窗。',
    ],
    acksEyebrow: '鸣谢名单',
    acksHeading: '感谢支持者',
    acksEmpty: '鸣谢名单随首位选择公开署名的月度支持者开启，默认尊重匿名意愿。',
    tierLabel: { patron: '生态赞助人', supporter: '月度支持者' },
    nav: {
      home: '首页',
      manual: '手册',
      packages: '包归档',
      native: '原生模块',
      media: '图库',
      sponsor: '赞助',
    },
    contact: {
      github: 'https://github.com/emacs-taf',
      telegram: { label: 'Telegram 群组', href: 'https://t.me/+4X48uOJC0KBkOWY1' },
      archive: '/packages/',
      native: '/native/',
      media: '/media/',
    },
    theme: '切换配色',
  },
};

export function sponsorData(language) {
  return {
    ...copy[language],
    afdianUrl: AFDIAN_URL,
    sponsors,
  };
}
