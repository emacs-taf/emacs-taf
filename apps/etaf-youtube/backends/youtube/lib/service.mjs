// YouTube business operations over direct HTTP InnerTube sessions.
// Public feeds, search, channels, playlists, videos, comments, Shorts and Live
// all work without signing in; personal feeds and mutations require auth.json.
import { fail, LOGIN_HINT, HELP_PREFIX } from './runtime.mjs';
import { account, listing, video, comments, all, first, text, cursor } from './response.mjs';

const FEEDS = {
  home: 'FEwhat_to_watch',
  subscriptions: 'FEsubscriptions',
  history: 'FEhistory',
  liked: 'VLLL',
  'watch-later': 'VLWL',
};

const PERSONAL_FEEDS = {
  subscriptions: '订阅内容',
  history: '观看历史',
  playlists: '播放列表',
  'watch-later': '稍后观看',
  liked: '喜欢的视频',
};

// Official public YouTube topic hubs for zero-login guest discovery on Home.
const GUEST_DISCOVERY_HUBS = [
  { id: 'UCtFRv9O2AHqOZjjynzrv-xg', title: '学习与科技' },
  { id: 'UC-9-kyTW8ZkZNDHQJ6FgpwQ', title: '音乐' },
  { id: 'UC4R8DWoMoI7CAwX8_LjQHig', title: '直播' },
  { id: 'UCYfdidRxbB8Qhf0Nx7ioOYw', title: '新闻' },
  { id: 'UCOpNcN46UbXVtpKMrmU4Abg', title: '游戏' },
];

const LIVE_HUB_ID = 'UC4R8DWoMoI7CAwX8_LjQHig';

function guestDiscoveryFilters(activeHubId) {
  return GUEST_DISCOVERY_HUBS.map(hub => ({
    title: hub.title,
    selected: hub.id === activeHubId,
    cursor: Buffer.from(JSON.stringify({ v: 1, endpoint: 'browse', browse_id: hub.id, kind: 'items' })).toString('base64url'),
    params: '',
    id: hub.id,
  }));
}

function requireSignedIn(s, label) {
  if (!s.authenticated) {
    fail('auth', `${label}需要登录 YouTube 账号`, LOGIN_HINT, { needHuman: true });
  }
}

export function videoId(value) {
  let id = value || '';
  if (/^https?:\/\//.test(id)) {
    const url = new URL(id);
    if (url.hostname === 'youtu.be') id = url.pathname.slice(1);
    else if (['youtube.com', 'www.youtube.com', 'm.youtube.com', 'music.youtube.com'].includes(url.hostname)) {
      id = url.searchParams.get('v') || url.pathname.split('/').filter(Boolean).at(-1) || '';
    }
  }
  if (!/^[A-Za-z0-9_-]{11}$/.test(id)) fail('usage', '需要 11 位 YouTube 视频 ID 或视频链接', `${HELP_PREFIX} help video`);
  return id;
}

export async function check(s) {
  requireSignedIn(s, '查看账号信息');
  const result = account(await s.request('account/account_menu', {}, { requireAuth: true }));
  if (!result.signed_in) fail('auth', 'YouTube 没有返回当前账号', LOGIN_HINT, { needHuman: true });
  return result;
}

export async function feed(s, name) {
  if (Object.hasOwn(PERSONAL_FEEDS, name)) {
    requireSignedIn(s, `查看「${PERSONAL_FEEDS[name]}」`);
  }
  if (name === 'home') {
    const home = listing(await s.request('browse', { browseId: FEEDS.home }));
    if (home.items.length > 0 || s.authenticated) return home;
    // YouTube hides personalized Home without watch history; serve official public
    // topic hubs in guest mode so first-time users can browse and watch immediately.
    const defaultHub = GUEST_DISCOVERY_HUBS[0];
    const discovered = listing(await s.request('browse', { browseId: defaultHub.id }));
    return {
      ...discovered,
      title: '探索（游客模式）',
      filters: guestDiscoveryFilters(defaultHub.id),
    };
  }
  if (FEEDS[name]) return listing(await s.request('browse', { browseId: FEEDS[name] }));
  if (name === 'playlists') return listing((await s.page('/feed/playlists')).initial);
  if (name === 'shorts') {
    const page = await s.page('/shorts');
    const id = page.initial?.replacementEndpoint?.reelWatchEndpoint?.videoId;
    const current = id ? await details(s, id) : video(page);
    if (!current) fail('external', 'YouTube Shorts 返回格式已变化，未取得短视频', `${HELP_PREFIX} feed home`);
    return {
      title: 'Shorts',
      items: [{ ...current, kind: 'short' }],
      next: cursor('reel/reel_watch_sequence', page.initial.sequenceContinuation, 'shorts'),
    };
  }
  if (name === 'live') {
    try {
      const hub = listing(await s.request('browse', { browseId: LIVE_HUB_ID }));
      if (hub.items.length > 0) return { ...hub, title: hub.title || '直播' };
    } catch { /* fallback to filtered live search below */ }
    return listing(await s.request('search', { query: '直播', params: 'EgJAAQ%3D%3D' }), 'search');
  }
  fail('usage', `未知列表 ${name}`, `${HELP_PREFIX} help feed`);
}

export async function search(s, query, filter = 'all') {
  const filters = { all: '', videos: 'EgIQAQ%3D%3D', channels: 'EgIQAg%3D%3D', playlists: 'EgIQAw%3D%3D', live: 'EgJAAQ%3D%3D' };
  if (!Object.hasOwn(filters, filter) || !query?.trim()) fail('usage', '搜索需要关键词和有效筛选类型', `${HELP_PREFIX} help search`);
  return listing(await s.request('search', { query, ...(filters[filter] ? { params: filters[filter] } : {}) }), 'search');
}

export async function browse(s, id, params = '') {
  if (/^@[A-Za-z0-9_.\p{L}\p{N}-]+$/u.test(id)) {
    const handlePath = `/${encodeURIComponent(id).replace('%40', '@')}`;
    // Prefer lightweight InnerTube resolve_url JSON RPC before falling back to HTML.
    try {
      const resolved = await s.request('navigation/resolve_url', { url: `https://www.youtube.com${handlePath}` });
      const ep = resolved?.endpoint?.browseEndpoint;
      if (ep?.browseId) {
        return listing(await s.request('browse', {
          browseId: ep.browseId,
          ...((params || ep.params) ? { params: params || ep.params } : {}),
        }));
      }
    } catch { /* fall back to direct page GET */ }
    return listing((await s.page(handlePath)).initial);
  }
  if (!/^(UC|PL|UU|VL)[A-Za-z0-9_-]+$/.test(id) && !['WL', 'LL'].includes(id)) {
    fail('usage', '需要频道 ID、@handle 或播放列表 ID', `${HELP_PREFIX} help browse`);
  }
  if (['WL', 'LL', 'VLWL', 'VLLL'].includes(id)) requireSignedIn(s, '查看个人播放列表');
  const browseId = id.startsWith('UC') || id.startsWith('VL') ? id : `VL${id}`;
  return listing(await s.request('browse', { browseId, ...(params ? { params } : {}) }));
}

export async function details(s, id) {
  const result = video(await s.page(`/watch?v=${videoId(id)}`));
  if (!result) fail('notfound', '视频不可用或当前账号没有观看权限', `${HELP_PREFIX} search <关键词>`);
  return result;
}

export function decodeCursor(value) {
  let c;
  try { c = JSON.parse(Buffer.from(value, 'base64url').toString()); } catch { /* rejected below */ }
  const validEndpoint = ['browse', 'search', 'next', 'reel/reel_watch_sequence'].includes(c?.endpoint);
  const validKind = ['items', 'comments', 'shorts'].includes(c?.kind);
  const hasToken = typeof c?.token === 'string' && c.token.length > 0 && c.token.length <= 24000;
  const hasBrowseHub = c?.endpoint === 'browse' && c?.kind === 'items'
    && typeof c?.browse_id === 'string' && /^(UC|FE)[A-Za-z0-9_-]+$/.test(c.browse_id);
  if (c?.v !== 1 || !validEndpoint || !validKind || (!hasToken && !hasBrowseHub)) {
    fail('usage', '无效的分页标记，请重新打开列表', `${HELP_PREFIX} feed home`);
  }
  return c;
}

export async function more(s, encoded) {
  const c = decodeCursor(encoded);
  if (c.browse_id) {
    const res = listing(await s.request('browse', { browseId: c.browse_id }), 'browse');
    const isGuestHub = GUEST_DISCOVERY_HUBS.some(h => h.id === c.browse_id);
    return isGuestHub
      ? { ...res, title: '探索（游客模式）', filters: guestDiscoveryFilters(c.browse_id) }
      : res;
  }
  const data = await s.request(c.endpoint, c.kind === 'shorts' ? { sequenceParams: c.token } : { continuation: c.token });
  if (c.kind === 'shorts') return {
    items: (data.entries || []).map(x => first(x, 'reelWatchEndpoint')?.videoId).filter(Boolean).map(id => ({
      kind: 'short', id, title: 'Shorts', needs_details: true, thumbnail: `https://i.ytimg.com/vi/${id}/hqdefault.jpg`,
      duration: 'Shorts', author: '', channel_id: '', views: '', published: '',
    })),
    next: cursor(c.endpoint, data.continuationEndpoint?.continuationCommand?.token, 'shorts'),
  };
  return c.kind === 'comments' ? comments(data, c.video_id) : listing(data, c.endpoint);
}

export async function discussion(s, id) {
  const current = await details(s, id);
  if (!current.comments_next) return { items: [], next: null, can_comment: false, message: '此视频的评论已关闭或不可用' };
  return more(s, current.comments_next);
}

/** Mutations are never retried. The caller must explicitly supply --yes. */
export async function action(s, operation, target, flags) {
  const videoActions = ['like', 'dislike', 'unrate', 'save', 'comment'];
  if (videoActions.includes(operation)) target = videoId(target);
  else if (!['subscribe', 'unsubscribe'].includes(operation)) fail('usage', `未知动作 ${operation}`, `${HELP_PREFIX} help action`);
  if (['subscribe', 'unsubscribe'].includes(operation) && !/^UC[A-Za-z0-9_-]{22}$/.test(target)) {
    fail('usage', '订阅操作需要频道 ID', `${HELP_PREFIX} help action`);
  }
  if (operation === 'comment' && !flags.text?.trim()) fail('usage', '评论需要 --text', `${HELP_PREFIX} help action`);
  if (operation === 'save' && flags.playlist && !/^(WL|PL[A-Za-z0-9_-]+)$/.test(flags.playlist)) {
    fail('usage', '保存目标必须是稍后观看 WL 或自己的播放列表 ID', `${HELP_PREFIX} feed playlists`);
  }
  const preview = { operation, target, text: flags.text || null, playlist: flags.playlist || null };
  if (!flags.yes || flags['dry-run']) return { ...preview, status: 'preview', committed: false, verified: false };

  requireSignedIn(s, '执行账号操作');
  let endpoint, body, expected, verify;
  if (['like', 'dislike', 'unrate'].includes(operation)) {
    const page = await s.page(`/watch?v=${target}`);
    expected = { like: 'LIKE', dislike: 'DISLIKE', unrate: 'INDIFFERENT' }[operation];
    if (video(page)?.like_status === expected) return { ...preview, status: 'unchanged', committed: false, verified: true };
    const ep = all(page.initial, 'likeEndpoint').find(x => x.status === expected);
    if (!ep) fail('blocked', '此账号不能对该视频评分', `${HELP_PREFIX} check`);
    endpoint = `like/${{ like: 'like', dislike: 'dislike', unrate: 'removelike' }[operation]}`;
    const key = { like: 'likeParams', dislike: 'dislikeParams', unrate: 'removeLikeParams' }[operation];
    body = { target: ep.target, params: ep[key] };
    verify = async () => (await details(s, target)).like_status === expected;
  } else if (operation === 'subscribe' || operation === 'unsubscribe') {
    const raw = await s.request('browse', { browseId: target });
    const button = first(raw, 'subscribeButtonRenderer');
    const subscribed = button?.subscribed;
    expected = operation === 'subscribe';
    if (subscribed === expected) return { ...preview, status: 'unchanged', committed: false, verified: true };
    const ep = first(raw, expected ? 'subscribeEndpoint' : 'unsubscribeEndpoint');
    if (!ep) fail('blocked', '此账号不能更改该频道的订阅', `${HELP_PREFIX} check`);
    endpoint = `subscription/${operation}`;
    body = { channelIds: [target], ...(ep.params ? { params: ep.params } : {}) };
    verify = async () => first(await s.request('browse', { browseId: target }), 'subscribeButtonRenderer')?.subscribed === expected;
  } else if (operation === 'save') {
    const playlist = flags.playlist || 'WL';
    if (!/^(WL|PL[A-Za-z0-9_-]+)$/.test(playlist)) fail('usage', '保存目标必须是稍后观看 WL 或自己的播放列表 ID', `${HELP_PREFIX} feed playlists`);
    endpoint = 'browse/edit_playlist';
    body = { playlistId: playlist, actions: [{ action: 'ACTION_ADD_VIDEO', addedVideoId: target }] };
    verify = async response => response.status === 'STATUS_SUCCEEDED'
      && (first(response, 'playlistEditResults') || []).some(x => first(x, 'videoId') === target);
  } else if (operation === 'comment') {
    const current = await discussion(s, target);
    if (!current.can_comment) {
      fail('blocked',
        current.requires_channel ? '当前账号尚未创建 YouTube 频道；请先在网页创建频道后再评论' : '此视频不能发表评论',
        LOGIN_HINT, { needHuman: true });
    }
    endpoint = 'comment/create_comment';
    body = { createCommentParams: current.comment_params, commentText: flags.text };
    verify = async response => all(response, 'commentEntityPayload').some(x => text(x.properties?.content) === flags.text)
      || all(response, 'commentRenderer').some(x => text(x.contentText) === flags.text);
  }
  // Never retry a state-changing mutation request.
  const response = await s.request(endpoint, body, { retry: false, requireAuth: true });
  const errors = all(response, 'alertRenderer').filter(x => x.type === 'ERROR');
  if (errors.length) fail('external', errors.map(x => text(x.text)).join('; '), `${HELP_PREFIX} check`);
  let verified = false, verificationError = '';
  try { verified = await verify(response); } catch (error) { verificationError = error.message; }
  return {
    ...preview,
    status: verified ? 'confirmed' : 'submitted',
    committed: verified ? true : null,
    verified,
    ...(verified ? {} : { warning: '请求已提交，但回读未确认。不要自动重发。', verification_error: verificationError }),
  };
}
