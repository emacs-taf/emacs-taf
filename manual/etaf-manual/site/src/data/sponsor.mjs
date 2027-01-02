// Single truth source loader and bilingual copy for the 2 standalone ETAF
// sponsor pages:
//   1. /sponsor/  (/zh-cn/sponsor/)  — Sponsorship action page (in-place steps:
//      amount & profile -> QR / card payment -> thank-you & optional quick chat)
//   2. /sponsors/ (/zh-cn/sponsors/) — Sponsors wall (brands, projects,
//      supporters, quotes and supporter-built GitHub / ETAF projects together)

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import registry from './sponsors.json' with { type: 'json' };

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PUBLIC_CANDIDATES = [
  path.resolve(process.cwd(), 'public'),
  path.resolve(process.cwd(), 'manual/etaf-manual/site/public'),
  path.resolve(__dirname, '../../public'),
  path.resolve(__dirname, '../public'),
];

export const AFDIAN_URL = registry.payment.afdian_url;
export const sponsorsRegistry = registry;
export const sponsors = registry.sponsors;

function paymentQrReady(urlPath) {
  if (!urlPath || typeof urlPath !== 'string') return false;
  if (urlPath.startsWith('https://')) return true;
  if (!urlPath.startsWith('/')) return false;
  const rel = urlPath.replace(/^\/+/, '');
  return PUBLIC_CANDIDATES.some((dir) => fs.existsSync(path.join(dir, rel)));
}

export function resolveTierForAmount(amountCny) {
  const n = Number(amountCny) || 0;
  const sorted = [...registry.tiers].sort((a, b) => b.min_cny - a.min_cny);
  for (const tier of sorted) {
    if (n >= tier.min_cny) return tier.id;
  }
  return 'coffee';
}

export function partitionSponsors(entries = registry.sponsors) {
  const allEntries = entries || [];
  const anonymousCount = allEntries.filter((item) => item && item.public === false).length;
  const ascEntries = allEntries
    .filter((item) => item && item.public !== false)
    .slice()
    .sort(
      (a, b) =>
        String(a.since || '').localeCompare(String(b.since || '')) ||
        String(a.name || '').localeCompare(String(b.name || '')),
    )
    .map((item, idx) => ({
      ...item,
      seat_no: item.seat_no || idx + 1,
    }));

  // Display newest sponsors first while preserving permanent chronological #seat_no
  const publicEntries = ascEntries.slice().reverse();
  const past = publicEntries.filter((item) => item.status === 'past');
  const active = publicEntries.filter((item) => (item.status || 'active') === 'active');

  const featured = active.filter(
    (item) => item.featured === true || item.tier === 'patron' || item.kind === 'brand' || item.kind === 'project',
  );
  const featuredIds = new Set(featured.map((item) => item.id));
  const supporters = active.filter((item) => !featuredIds.has(item.id));

  const activeTotalCny = active.reduce((sum, item) => sum + (Number(item.amount_cny) || 0), 0);
  const goalCny = Number(registry.monthly_goal_cny) || 0;
  const coveragePct = goalCny > 0 ? Math.min(100, Math.round((activeTotalCny / goalCny) * 100)) : 0;

  const dates = ascEntries.map((s) => String(s.since || '')).filter(Boolean).sort();

  return {
    publicCount: publicEntries.length,
    activeSponsors: active,
    featured,
    supporters,
    past,
    wallSummary: {
      public_count: active.length,
      anonymous_count: anonymousCount,
      first_since: dates[0] || '',
      latest_since: dates[dates.length - 1] || '',
    },
    goalStats: {
      goalCny,
      activeTotalCny,
      coveragePct,
    },
  };
}

export function landingSponsors(language) {
  const { activeSponsors } = partitionSponsors();
  return {
    eyebrow: language === 'zh' ? '感谢赞助者' : 'Supported by',
    cta: language === 'zh' ? '查看全部赞助者' : 'All sponsors',
    href: language === 'zh' ? '/zh-cn/sponsors/' : '/sponsors/',
    items: activeSponsors.map((s) => ({
      id: s.id,
      name: s.name,
      href: s.url || s.github || '',
      kind: s.kind || 'individual',
      avatar: s.avatar || '',
    })),
  };
}

const copy = {
  en: {
    lang: 'en',
    base: '/',
    sponsorHref: '/sponsor/',
    sponsorsHref: '/sponsors/',
    otherSponsorHref: '/zh-cn/sponsor/',
    otherSponsorsHref: '/zh-cn/sponsors/',
    otherLabel: '简体中文',
    pageMeta: {
      sponsor: {
        title: 'Sponsor ETAF',
        heading: 'Support ETAF',
        lead: 'Support package maintenance, new package development, and archive hosting via WeChat Pay or Alipay.',
        leadWithCard: 'One-time via WeChat Pay or Alipay, or monthly by card.',
        switchLabel: 'View sponsors',
      },
      sponsors: {
        title: 'Sponsors — ETAF',
        heading: 'Sponsors',
        lead: 'Companies, open-source projects, and developers backing ETAF.',
        switchLabel: 'Become a sponsor',
      },
    },
    story: [
      {
        index: '01',
        title: 'What ETAF builds',
        body: 'Declarative components, cascading styles, and pixel-accurate Box, Flex, and Grid layout inside native GNU Emacs—powering rich text-native apps across docs, media, chat, and games.',
      },
      {
        index: '02',
        title: 'Where your support goes',
        body: 'Every package is free software under GPL-3.0. Sponsorships cover AI coding subscriptions, etaf.top hosting and archive mirrors, ongoing package maintenance, and new app development.',
      },
      {
        index: '03',
        title: 'How supporters are credited',
        body: 'Once confirmed, each supporter receives a permanent listing number, with their avatar and link shown in the homepage footer, the Sponsors table, and on GitHub, plus a personal badge.',
      },
    ],
    tierCopy: {
      coffee: {
        name: 'Supporter',
        cadenceOnce: 'one-time',
        cadenceMonthly: '/ mo',
        perk: 'Optional credit on the Sponsors page, or stay anonymous.',
      },
      supporter: {
        name: 'Supporter',
        cadenceOnce: 'one-time',
        cadenceMonthly: '/ mo',
        perk: 'Listed on the Sponsors page and main GitHub README.',
      },
      patron: {
        name: 'Featured Sponsor',
        cadenceOnce: 'one-time',
        cadenceMonthly: '/ mo',
        perk: 'Featured with your logo and link on the Sponsors page, the etaf.top homepage, and GitHub.',
      },
    },
    wizard: {
      modeOnce: 'One-time · WeChat / Alipay',
      modeMonthly: 'Monthly · Card',
      amountLabel: 'Amount (CNY)',
      customAmountPlaceholder: 'Any amount',
      visLabel: 'Visibility',
      visPublic: 'Public',
      visAnon: 'Anonymous',
      visPublicHint: 'Listed on the Sponsors page, homepage, and GitHub README once confirmed.',
      visAnonHint: 'Your name and link stay private; counted as anonymous.',
      optionalHint: 'Public credit (optional)',
      nameLabel: 'Display name',
      namePlaceholder: 'Your name, handle, brand, or project',
      logoPickBtn: 'Upload avatar',
      logoPickedBtn: 'Remove avatar',
      inviteBanner: 'We have received your ¥{amount}. Choose how you would like to be listed.',
      inviteSubmitBtn: 'Save listing',
      urlLabel: 'Link (optional)',
      urlPlaceholder: 'GitHub, website, blog, or social profile',
      taglineLabel: 'Short bio (optional)',
      taglinePlaceholder: 'Shown under your name',
      emailLabelOnce: 'Email (optional, private)',
      emailLabelMonthly: 'Email (required, private)',
      emailPlaceholderMonthly: 'For receipts and cancellation',
      emailPlaceholderOnce: 'To edit your listing later',
      nextOnceBtn: 'Continue to payment',
      nextMonthlyBtn: 'Continue to checkout',
      submittingBtn: 'Working...',
      backBtn: 'Back',
      usdApprox: 'Billed monthly in USD',
      cardMethodsHint: 'Visa · Mastercard · Amex · Apple Pay · Cancel anytime',
      cardPanelHeading: 'Monthly support · {amount}',
      cardPanelNote: 'Receipts and a one-click cancellation link go to {email}.',
      cardHolderLabel: 'Name on card',
      cardHolderPlaceholder: 'Full name',
      cardNumberLabel: 'Card number',
      cardExpiryLabel: 'Expiration (MM/YY)',
      cardCvcLabel: 'Security code (CVC)',
      cardConfirmBtn: 'Subscribe · {amount}',
      cardFillTestBtn: 'Fill test card (4242)',
      errorCardHolder: 'Enter the name on your card (no digits).',
      errorCardNumber: 'Enter a valid card number.',
      errorCardExpiry: 'Enter a valid expiration date (MM/YY).',
      errorCardCvc: 'Enter a valid 3-digit security code (4 digits for Amex).',
      errorInvalidEmail: 'Enter a valid email address (e.g. you@example.com).',
      cardLocalFoot: 'Local preview does not charge real money. Live deployments use encrypted Creem checkout once CREEM_API_KEY is configured.',
      payHeadingNamed: 'WeChat Pay or Alipay · {amount}',
      payNoteNamed: 'Please add "{name}" as the payment note so we can match your payment.',
      payCopyNameBtn: 'Copy name',
      payCopiedNameBtn: 'Copied',
      payHeadingAnon: 'WeChat Pay or Alipay · {amount}',
      payNoteAnon: 'Anonymous support needs no payment note.',
      wechatTitle: 'WeChat Pay',
      alipayTitle: 'Alipay',
      qrMissingWechat: 'WeChat Pay QR code unavailable.',
      qrMissingAlipay: 'Alipay QR code unavailable.',
      confirmPaidBtn: "I've completed payment",
      confirmingBtn: 'Saving...',
      cardGatewayPending: 'Monthly card billing is not enabled yet. Please use WeChat Pay or Alipay for now.',
      errorInvalidAmount: 'Enter an amount between ¥1 and ¥100,000.',
      errorInvalidUrl: 'Enter a valid https link, e.g. github.com/yourname.',
      errorNeedName: 'Enter a display name, or choose Anonymous.',
      errorNeedEmailMonthly: 'An email address is required for monthly receipts and cancellation.',
      previewEyebrow: 'How you will appear',
      previewViewAll: 'All sponsors',
      previewNamePlaceholder: 'Your name',
      previewPending: 'Pending',
      previewAnonNote: 'Anonymous supporters are not listed by name; they are counted in the summary above the table.',
      colophon: 'Avatar: GitHub links use your GitHub avatar and websites use their site icon. For social profiles or no link, upload one, or a generated pattern is used.',
      thanksTitle: 'Thank you for supporting ETAF!',
      thanksSub: 'A few optional questions below — fill in what you like, or skip straight to the Sponsors page.',
      surveyQ1: 'Which ETAF packages do you use?',
      surveyQ1Other: 'Other packages...',
      surveyQ2Check: 'Showcase something I built with ETAF alongside my name',
      surveyBuiltName: 'Project name',
      surveyBuiltUrl: 'Repository or website (https://...)',
      surveyBuiltSummary: 'What it does, in one line',
      surveyQ3: 'Note or feedback',
      surveyQ3Placeholder: 'Share a note, feedback, or what you would like to see next...',
      surveyPublicCheck: 'Display this note publicly under my name on the Sponsors page',
      surveySubmitBtn: 'Save',
      surveySkipBtn: 'Skip to Sponsors',
      surveyDoneTitle: 'Saved — thank you!',
      surveyDoneLead: 'Your details have been recorded.',
      copyBadgeBtn: 'Copy GitHub badge Markdown',
      copiedBadgeBtn: 'Copied!',
    },
    wall: {
      featuredHeading: 'Sponsors',
      supportersHeading: 'Sponsors',
      pastHeading: 'Past Supporters',
      metaSupporters: 'Supporters',
      metaAnon: 'Anonymous',
      metaAnonUnit: '',
      metaFirst: 'First backed',
      metaLatest: 'Latest',
      metaGithubSync: 'Synced on GitHub',
      colSeat: '#',
      colSupporter: 'Supporter',
      colLink: 'Link',
      colNotes: 'Note & Ecosystem',
      colDate: 'Sponsored',
      usingLabel: 'Uses',
      usingMoreSuffix: ', etc.',
      builtLabel: 'Built',
      monthlyTag: 'Monthly',
      repeatTag: '{n}× supporter',
      fundNote: 'Every package is free software under GPL-3.0. Sponsorships help cover AI coding subscriptions, etaf.top hosting and archive mirrors, and ongoing package maintenance and new app development.',
      claimBadgeBtn: 'Claim GitHub badge or edit listing',
      empty: 'No public sponsors yet. Be the first to back ETAF and feature your project or website here.',
    },
    manage: {
      triggerLink: 'Already a supporter? Edit your listing',
      triggerLinkWithCard: 'Already a supporter? Edit your listing or manage billing',
      dialogTitle: 'Manage sponsorship',
      closeLabel: 'Close',
      emailLabel: 'Email address',
      emailPlaceholder: 'you@example.com',
      lookupBtn: 'Send verification code',
      codeSentHint: 'Enter the 6-digit code sent to your email.',
      codeLabel: 'Verification code',
      codePlaceholder: '123456',
      verifyBtn: 'Continue',
      sandboxCodePrefix: 'Local test code:',
      summaryPrefix: 'Total contributed:',
      portalBtn: 'Manage billing or cancel subscription',
      copyBadgeBtn: 'Copy GitHub badge Markdown',
      editHeading: 'Public listing',
      publicToggleLabel: 'Display my name and link on the Sponsors page',
      logoPickBtn: 'Update logo',
      saveProfileBtn: 'Save changes',
      savedImmediateMsg: 'Changes saved.',
      savedQueuedMsg: 'Submitted — your current listing stays live while the new link or logo is reviewed.',
    },
    tierLabel: { patron: 'Supporter', supporter: 'Supporter', coffee: 'Supporter' },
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
    sponsorHref: '/zh-cn/sponsor/',
    sponsorsHref: '/zh-cn/sponsors/',
    otherSponsorHref: '/sponsor/',
    otherSponsorsHref: '/sponsors/',
    otherLabel: 'English',
    pageMeta: {
      sponsor: {
        title: '支持 ETAF 长期维护',
        heading: '支持 ETAF 长期维护',
        lead: '通过微信或支付宝扫码支持，可以公开署名并附上主页链接，也可以匿名。',
        leadWithCard: '微信或支付宝单次扫码，或银行卡按月自动续费。',
        switchLabel: '查看赞助者名单',
      },
      sponsors: {
        title: '赞助者 — ETAF',
        heading: '赞助者',
        lead: '支持 ETAF 持续开发的品牌、开源项目与个人开发者。',
        switchLabel: '支持 ETAF',
      },
    },
    story: [
      {
        index: '01',
        title: 'ETAF 在做什么',
        body: '把声明式组件、CSS 级联样式与像素级 Box / Flex / Grid 布局带入原生 Emacs，让纯文本界面也能构建文档、阅读、影音、社交与游戏等各类应用。',
      },
      {
        index: '02',
        title: '赞助去向',
        body: '全系均按 GPL-3.0 免费开源。赞助用于 AI 开发工具订阅、etaf.top 域名与归档镜像运维，并重点投入现有包的持续维护与更多新包、新应用的研发。',
      },
      {
        index: '03',
        title: '给赞助者的致谢',
        body: '每位赞助者确认到账后，按时间顺序获得永久席位编号，头像与链接会同步展示在官网首页底部、赞助者名录表与 GitHub 主页，并附专属徽章。',
      },
    ],
    tierCopy: {
      coffee: {
        name: '日常支持',
        cadenceOnce: '单次',
        cadenceMonthly: '/ 月',
        perk: '可署名列入支持者名单，也可留空匿名。',
      },
      supporter: {
        name: '个人支持',
        cadenceOnce: '单次',
        cadenceMonthly: '/ 月',
        perk: '列入官网赞助者名单与 GitHub 主仓 README。',
      },
      patron: {
        name: '品牌与项目',
        cadenceOnce: '单次',
        cadenceMonthly: '/ 月',
        perk: '独立栏目展示名称、链接与简介，同步至官网首页与 GitHub 组织主页。',
      },
    },
    wizard: {
      modeOnce: '单次 · 微信 / 支付宝',
      modeMonthly: '按月 · 银行卡',
      amountLabel: '金额（元）',
      customAmountPlaceholder: '任意金额',
      visLabel: '展示方式',
      visPublic: '公开署名',
      visAnon: '匿名支持',
      visPublicHint: '到账确认后显示在赞助者名单、官网首页底部和 GitHub README。',
      visAnonHint: '不显示名字和链接，只计入匿名支持人数。',
      optionalHint: '公开署名（选填）',
      nameLabel: '显示名称',
      namePlaceholder: '名字、昵称、品牌或项目名',
      logoPickBtn: '上传头像',
      logoPickedBtn: '移除头像',
      inviteBanner: '已确认收到 ¥{amount}，请选择展示方式并填写信息。',
      inviteSubmitBtn: '保存展示信息',
      urlLabel: '链接（选填）',
      urlPlaceholder: 'GitHub、个人网站、博客或社交主页',
      taglineLabel: '一句话介绍（选填）',
      taglinePlaceholder: '显示在名字下方',
      emailLabelOnce: '邮箱（选填，不公开）',
      emailLabelMonthly: '邮箱（必填，不公开）',
      emailPlaceholderMonthly: '用于接收账单和取消订阅',
      emailPlaceholderOnce: '用于日后修改展示信息',
      nextOnceBtn: '下一步：扫码支付',
      nextMonthlyBtn: '前往银行卡付款',
      submittingBtn: '稍候...',
      backBtn: '返回修改',
      usdApprox: '按美元扣款 · 约 ¥{cny} / 月',
      cardMethodsHint: '支持 Visa · Mastercard · Amex · Apple Pay · 随时自助取消',
      cardPanelHeading: '银行卡按月自动续费 · {amount}',
      cardPanelNote: '每月账单收据与一键退订链接发送至 {email}。',
      cardHolderLabel: '持卡人姓名',
      cardHolderPlaceholder: '卡面拼音或姓名',
      cardNumberLabel: '银行卡号',
      cardExpiryLabel: '有效期 (MM/YY)',
      cardCvcLabel: '安全码 (CVC)',
      cardConfirmBtn: '确认开通按月支持（{amount}）',
      cardFillTestBtn: '填入测试卡号',
      errorCardHolder: '请填写有效的持卡人姓名（仅限中英文姓名，不含数字）。',
      errorCardNumber: '银行卡号无效，请检查发卡行卡号位数与数字。',
      errorCardExpiry: '请填写未过期的有效年月（格式 MM/YY，如 08/29）。',
      errorCardCvc: '请填写有效的安全码（银联/Visa/Mastercard 为 3 位，Amex 为 4 位）。',
      errorInvalidEmail: '邮箱格式不正确（如 you@example.com）。',
      cardLocalFoot: '本机预览环境不产生真实扣款；线上配置 CREEM_API_KEY 后自动接入加密刷卡通道。',
      payHeadingNamed: '微信或支付宝扫码 · {amount}',
      payNoteNamed: '付款时请备注「{name}」，方便核对到账。',
      payCopyNameBtn: '复制名称',
      payCopiedNameBtn: '已复制',
      payHeadingAnon: '微信或支付宝扫码 · {amount}',
      payNoteAnon: '匿名支持无需填写备注。',
      wechatTitle: '微信支付',
      alipayTitle: '支付宝',
      qrMissingWechat: '微信收款码暂未上传。',
      qrMissingAlipay: '支付宝收款码暂未上传。',
      confirmPaidBtn: '我已付款',
      confirmingBtn: '保存中...',
      cardGatewayPending: '银行卡按月通道暂未开启，请先使用微信或支付宝扫码支持。',
      errorInvalidAmount: '请输入 1 到 100000 之间的金额。',
      errorInvalidUrl: '链接无效，请填写 https 链接，例如 github.com/你的账号。',
      errorNeedName: '请填写显示名称，或选择匿名支持。',
      errorNeedEmailMonthly: '按月支持需填写邮箱，用于接收账单与随时退订。',
      previewEyebrow: '名单预览',
      previewViewAll: '完整名单',
      previewNamePlaceholder: '你的名字',
      previewPending: '待确认',
      previewAnonNote: '匿名支持不显示在名单里，只计入名单上方的匿名支持人数。',
      colophon: '头像规则：GitHub 链接使用 GitHub 头像，个人网站使用站点图标；社交平台链接或未填链接时，可以上传头像，否则生成默认图案。',
      thanksTitle: '感谢你的支持！',
      thanksSub: '顺便聊聊（完全选填，不想填可直接跳去赞助者页）：',
      surveyQ1: '你平时在用哪些 ETAF 应用？',
      surveyQ1Other: '其他在用的包...',
      surveyQ2Check: '顺便展示我用 ETAF 写的项目（会挂在我的赞助信息里）',
      surveyBuiltName: '项目名称',
      surveyBuiltUrl: '项目链接（https://...）',
      surveyBuiltSummary: '一句话说明它是做什么的',
      surveyQ3: '留言或建议',
      surveyQ3Placeholder: '随便说两句鼓励的话，或者希望改进的地方...',
      surveyPublicCheck: '允许作为公开寄语显示在赞助者页我的名字下方（不勾则仅作者私下可见）',
      surveySubmitBtn: '保存提交',
      surveySkipBtn: '跳过，去看赞助者页',
      surveyDoneTitle: '已保存，再次感谢！',
      surveyDoneLead: '你的赞助信息与留言都已记录。',
      copyBadgeBtn: '复制 GitHub 支持者徽章 Markdown',
      copiedBadgeBtn: '已复制 Markdown',
    },
    wall: {
      featuredHeading: '赞助者名录',
      supportersHeading: '赞助者名录',
      pastHeading: '历史支持者',
      metaSupporters: '公开支持者',
      metaAnon: '匿名支持',
      metaAnonUnit: '笔',
      metaFirst: '首笔支持',
      metaLatest: '最近支持',
      metaGithubSync: '已同步至 GitHub',
      colSeat: '#',
      colSupporter: '赞助者',
      colLink: '链接',
      colNotes: '寄语与生态足迹',
      colDate: '赞助时间',
      usingLabel: '在用',
      usingMoreSuffix: ' 等',
      builtLabel: '作品',
      monthlyTag: '按月支持',
      repeatTag: '累计 {n} 次',
      fundNote: '全系均按 GPL-3.0 免费开源。赞助用于 AI 开发工具订阅、etaf.top 域名与归档镜像运维，重点支撑现有包的持续维护与更多新包、新应用的研发。',
      claimBadgeBtn: '认领 GitHub 徽章 / 修改展示信息',
      empty: '目前还没有公开署名的赞助者，欢迎成为第一位支持者并展示你的品牌网站或 GitHub 项目。',
    },
    manage: {
      triggerLink: '已赞助？修改公开展示信息',
      triggerLinkWithCard: '已赞助？修改展示信息 / 管理银行卡按月订阅',
      dialogTitle: '管理我的赞助',
      closeLabel: '关闭',
      emailLabel: '赞助时填写的邮箱',
      emailPlaceholder: 'you@example.com',
      lookupBtn: '发送 6 位验证码',
      codeSentHint: '请输入发送到邮箱的 6 位数字验证码。',
      codeLabel: '6 位验证码',
      codePlaceholder: '123456',
      verifyBtn: '验证并进入管理',
      sandboxCodePrefix: '本地沙盒验证码（点击填入）：',
      summaryPrefix: '累计支持：',
      portalBtn: '打开银行卡账单中心（换卡 / 取消下月自动续费）',
      copyBadgeBtn: '复制 GitHub 支持者徽章 Markdown',
      editHeading: '修改公开展示名片',
      publicToggleLabel: '在赞助者名单公开展示我的名称与链接',
      logoPickBtn: '上传或更换图标',
      saveProfileBtn: '保存修改',
      savedImmediateMsg: '展示信息已更新。',
      savedQueuedMsg: '已提交修改；当前线上展示保持不变，新外链或新图标确认安全后自动替换。',
    },
    tierLabel: { patron: '支持者', supporter: '支持者', coffee: '支持者' },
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

export function sponsorData(language, view = 'sponsor') {
  const normalizedView = view === 'sponsors' ? 'sponsors' : 'sponsor';
  const base = copy[language];
  const isWall = normalizedView === 'sponsors';
  const pagePath = isWall ? base.sponsorsHref : base.sponsorHref;
  const otherHref = isWall ? base.otherSponsorsHref : base.otherSponsorHref;
  const switchHref = isWall ? base.sponsorHref : base.sponsorsHref;
  const meta = base.pageMeta[normalizedView];
  const partitioned = partitionSponsors(registry.sponsors);
  const tiers = registry.tiers.map((tier) => ({
    ...tier,
    ...base.tierCopy[tier.id],
    price: `¥${tier.amount_cny}`,
  }));
  const surveyApps = registry.survey_apps.map((app) => ({
    id: app.id,
    label: language === 'zh' ? (app.label_zh || app.label) : (app.label_en || app.label),
  }));
  const payment = {
    ...registry.payment,
    wechat_qr_ready: paymentQrReady(registry.payment.wechat_qr),
    alipay_qr_ready: paymentQrReady(registry.payment.alipay_qr),
  };

  return {
    ...base,
    view: normalizedView,
    pagePath,
    switchHref,
    switchLabel: meta.switchLabel,
    other: { label: base.otherLabel, href: otherHref },
    title: meta.title,
    heading: meta.heading,
    lead: meta.lead,
    description: meta.lead,
    afdianUrl: AFDIAN_URL,
    payment,
    tiers,
    surveyApps,
    sponsors: registry.sponsors,
    ...partitioned,
    clientConfig: {
      lang: language,
      view: normalizedView,
      leadDefault: meta.lead,
      leadWithCard: meta.leadWithCard || meta.lead,
      sponsorHref: base.sponsorHref,
      sponsorsHref: base.sponsorsHref,
      apiBase: '/api/sponsor',
      githubOrgUrl: base.contact.github,
      archiveHref: base.contact.archive,
      packageSubpages: true,
      monthlyPlans: [
        { id: 'supporter-5', usd: 5, cny: 36 },
        { id: 'supporter-10', usd: 10, cny: 72 },
        { id: 'patron-20', usd: 20, cny: 145 },
        { id: 'patron-50', usd: 50, cny: 360 },
      ],
      payment,
      tiers: tiers.map((t) => ({
        id: t.id,
        amount_cny: t.amount_cny,
        min_cny: t.min_cny,
        name: t.name,
        perk: t.perk,
        cadenceOnce: t.cadenceOnce,
        cadenceMonthly: t.cadenceMonthly,
      })),
      tierLabel: base.tierLabel,
      wizard: base.wizard,
      wall: base.wall,
      manage: base.manage,
    },
  };
}
