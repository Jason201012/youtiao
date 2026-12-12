/// 更新链路的信任策略（安全审计 L-01 / L-02 / L-04 / L-13）。
///
/// 前提假设：Gitee 上的 update.json **可能被篡改或作者账号可能被盗**。本文件把
/// 「清单里所有外部可控字符串」的校验集中到一处，任何进入更新链路的 URL / 文本
/// 都必须先过这里：
///
/// - [isValidVersion]：版本号格式白名单（防拼进文件路径）；
/// - [isAllowedApkUrl]：APK 直链首跳必须落在作者发布仓的 releases/download 前缀下；
/// - [isAllowedRedirectTarget]：重定向逐跳只放宽到主机白名单（Gitee 附件会 302 到
///   `attach_files/` 与 `foruda.gitee.com` 等子域，故不能用路径前缀卡死后续跳）；
/// - [isAllowedReleaseUrl]：发行版页面外跳白名单；
/// - [clampReleaseNotes] / [clampShort]：清单文本字段长度上限。
///
/// 所有方法都是纯函数、零依赖，便于单元测试固化（见 test/update_policy_test.dart）。
/// 显式本地时区无关的纯函数集合，见文件头说明。
class UpdatePolicy {
  const UpdatePolicy._();

  /// 历史门槛（已退役）：v2.9.1 审计起签名改为**无条件强制**，见
  /// [requiresMandatorySignature]。常量保留仅供文档对照与测试矩阵可读。
  static const String signatureRequiredSinceVersion = '2.8.0';

  /// APK 下载体积硬上限（200 MB）。当前包体约 45 MB，留足余量；
  /// 超过即中止并删除半成品，防止投毒清单把存储写满（L-03）。
  static const int maxApkBytes = 200 * 1024 * 1024;

  /// 版本号最大长度（L-13）。
  static const int maxVersionChars = 32;

  /// 更新说明最大字符数（L-13）。投毒清单可塞入数 MB 文本拖垮更新弹窗。
  static const int maxReleaseNotesChars = 8000;

  /// URL 最大长度（L-13）。
  static const int maxUrlChars = 512;

  /// 手动跟随重定向的最大跳数（L-02）。
  static const int maxRedirects = 5;

  /// 单跳网络超时。
  static const Duration requestTimeout = Duration(seconds: 15);

  /// F-14：单次下载的**总时长**上限（10 分钟）。
  ///
  /// 此前只有「块间 15 秒超时」（`Stream.timeout` 每次收到数据就重置），
  /// 慢速 drip 攻击（每 10 秒喂几字节）可以让一次下载无限拖下去，长期占着
  /// 磁盘写入与连接。这里再按墙钟卡一道总闸。
  static const Duration maxDownloadDuration = Duration(minutes: 10);

  /// 版本号白名单：`数字.数字.数字` 开头，后续只允许字母数字与 `. + -`。
  /// 明确拒绝 `/` `\` 与 `..`，杜绝拼进文件路径。
  static final RegExp versionRe = RegExp(r'^\d+\.\d+\.\d+[A-Za-z0-9.+\-]*$');

  /// 当前（最新）发布仓的 release 页前缀。换仓时只改这一处，清单解析兜底
  /// 自动跟随，避免 `update.json` / 白名单 / 兜底 URL 三处再次分叉。
  static const String currentReleaseUrlPrefix =
      'https://gitee.com/jason1012/youtiao-releases-5/releases';

  /// 作者拥有的发布仓（APK 直链前缀，锁定 owner + repo + 路径）。
  ///
  /// 只校验 host 是不够的：`https://gitee.com/<任意人>/<任意仓>/releases/download/...`
  /// 都会命中 host 白名单，攻击者只需自己注册一个 Gitee 账号上传恶意 APK 即可。
  ///
  /// P1-1（v3.0.1 审计）：发布仓迁移 releases-3 → releases-4（releases-3 附件
  /// 配额满）时只改了 update.json、漏改本清单——所有已装版本的应用内下载
  /// 100% 被白名单拒绝，更新分发链整体断裂。换仓必须**清单与客户端双侧同步**；
  /// `test/v301_audit_fix_test.dart` 的发版护栏会读取仓库根 update.json 断言
  /// 两个 URL 都落在本清单内，未来换仓漏改此处 CI 直接红。
  ///
  /// P1-1（v3.2.3 审计）：Gitee releases-4 配额满后 v3.2.3 清单已迁 releases-5，
  /// 但本白名单与 [UpdateChecker.parseManifest] 的兜底仍停在 -4，旧版本用户
  /// 应用内下载与浏览器兜底双双失效。此处补齐 -5；历史仓保留仅供旧清单解析。
  ///
  /// P1-A（v3.2.4 审计）：枚举式白名单存在**分发死锁**——新仓必须等客户端先
  /// 升级才能被接受，而客户端升级恰恰只能从新仓下载。清单已强制 ECDSA 签名
  /// （唯一来源可信锚，见 [requiresMandatorySignature]），因此这里改由
  /// [isAllowedApkUrl] 按「gitee.com + 作者账号 + 固定发布仓命名 + releases/download
  /// 路径形态」做模式校验；本列表保留为历史精确前缀（兼容旧清单与测试），
  /// 不再是「未来换仓必须手改」的唯一门槛。
  static const List<String> apkUrlPrefixes = <String>[
    'https://gitee.com/jason1012/youtiao/releases/download/',
    'https://gitee.com/jason1012/youtiao-releases/releases/download/',
    'https://gitee.com/jason1012/youtiao-releases-2/releases/download/',
    'https://gitee.com/jason1012/youtiao-releases-3/releases/download/',
    'https://gitee.com/jason1012/youtiao-releases-4/releases/download/',
    'https://gitee.com/jason1012/youtiao-releases-5/releases/download/',
  ];

  /// 发行版页面（releaseUrl）前缀白名单：只允许作者各发布仓的 releases 页。
  static const List<String> releaseUrlPrefixes = <String>[
    'https://gitee.com/jason1012/youtiao/releases',
    'https://gitee.com/jason1012/youtiao-releases/releases',
    'https://gitee.com/jason1012/youtiao-releases-2/releases',
    'https://gitee.com/jason1012/youtiao-releases-3/releases',
    // P1-1（v3.0.1 审计）：与 apkUrlPrefixes 同步补 releases-4——否则清单
    // releaseUrl 被静默丢弃，「浏览器下载」兜底外跳回落旧仓 -3 的 tag 页。
    'https://gitee.com/jason1012/youtiao-releases-4/releases',
    // P1-1（v3.2.3 审计）：当前发布仓，-4 配额满后承接 v3.2.3 及后续版本。
    currentReleaseUrlPrefix,
  ];

  /// P1-A（v3.2.4 审计）：作者 Gitee 账号与发布仓命名形态。
  ///
  /// 仍锚定 `owner = jason1012` 与 `youtiao(-releases(-N)?)?` 仓名——只放宽
  /// 「仓序号」这一会随配额调整而变化的维度，不放宽 owner / host / 路径结构。
  /// 他人账号下的同名仓、作者账号下的非发布仓、非 releases/download 路径均拒绝。
  static const String _authorGiteeOwner = 'jason1012';
  static final RegExp _releaseRepoRe =
      RegExp(r'^youtiao(?:-releases(?:-[0-9]{1,3})?)?$');

  /// tag / 文件名段的通行字符（与 [sanitizeTag] 同源，禁止路径穿越与查询串）。
  static final RegExp _pathSegmentRe = RegExp(r'^[A-Za-z0-9._+\-]+$');

  /// 生成当前发布仓的 tag 页兜底 URL（tag 先过净化，防路径穿越 / 注入）。
  static String currentReleaseTagUrl(String tag) =>
      '$currentReleaseUrlPrefix/tag/${sanitizeTag(tag)}';

  /// 主机白名单（含子域）。Gitee 附件下载会 302 到 `foruda.gitee.com` 之类的
  /// 对象存储子域，故不能用「路径前缀」约束后续跳，只能约束主机。
  static const List<String> allowedHosts = <String>[
    'gitee.com',
    'github.com',
    'githubusercontent.com',
  ];

  /// 版本号是否合法（L-01）：非空、长度受限、且匹配 [versionRe]。
  static bool isValidVersion(String v) =>
      v.isNotEmpty && v.length <= maxVersionChars && versionRe.hasMatch(v);

  /// 清单是否**必须**携带合法签名（F-01 收口；P2-7 / P3-14 起改为无条件强制）。
  ///
  /// 判定口径的历史演进：
  /// - F-01：原实现把比较方向写反（`compareVersion(declared,'2.8.0') >= 0`），
  ///   导致 2.8.2 及所有未来版本反而**不要求**签名——攻击者删掉 `signature` 字段
  ///   即可绕过 C-2 验签。当时把语义收进本纯函数，由
  ///   `update_signature_gate_test.dart` 固化矩阵。
  /// - P3-1（v2.9.0 审计）：门槛与本地版本取并集，避免清单自报版本被改小后降级。
  /// - P2-7 / P3-14（v2.9.1 审计）：**一律强制**。原口径留了两条绕过面：
  ///   ① 清单自报版本 < 2.8.0 时门槛退化为「可选签名」——攻击者把 `version` 改小
  ///      并删除签名即可让清单被接受（虽不会下发旧版，但能静默压住修复推送）；
  ///   ② 预发布形态（如 `2.9.0-beta`）被整体豁免，长期停留在预发布版的设备
  ///      与 ① 拥有同一条投毒面。
  ///   现在不论自报版本与形态，缺签名 / 验签失败一律拒绝：清单签名是更新链路
  ///   唯一的「来源可信」锚（`apkSha256` 由同一份清单自带，只能证明文件与清单一致，
  ///   证明不了清单本身可信）。
  ///
  /// 参数 [declaredVersion] 保留，使调用点的「按版本判定」语义与测试矩阵无需改写。
  static bool requiresMandatorySignature(String declaredVersion) => true;

  /// 发行版页面兜底 URL 里的 tag 段净化（L-13）。
  ///
  /// tag 来自清单，会拼进 `…/releases/tag/<tag>`。虽然 URI 的 `..` 段无法把
  /// 浏览器带离 gitee.com（authority 不由 path 决定），但保留任意字符仍会让
  /// 「查看更新详情」跳到一个作者无法预期的页面。这里只留版本号常见字符。
  static final RegExp _tagUnsafeRe = RegExp(r'[^A-Za-z0-9._+\-]');

  /// 净化 tag：去掉非白名单字符后截断到 64 字符；空值返回空串。
  static String sanitizeTag(String? raw) {
    final t = (raw ?? '').trim();
    if (t.isEmpty) return '';
    return clampShort(t.replaceAll(_tagUnsafeRe, ''), max: 64);
  }

  /// 主机是否在白名单内（精确相等或为其子域）。
  static bool isAllowedHost(String host) {
    final h = host.toLowerCase();
    if (h.isEmpty) return false;
    for (final allowed in allowedHosts) {
      if (h == allowed || h.endsWith('.$allowed')) return true;
    }
    return false;
  }

  /// 基础校验：必须是 https、长度受限、主机在白名单内、端口为 443（缺省）。
  ///
  /// P3-1（v3.2.6 审计）：这里再前置一道路径净化——所有走白名单的 URL
  /// （APK 首跳 / 重定向逐跳 / release 页）都先过 [_hasUnsafePath]。
  static bool _isHttpsAllowedHost(String url) {
    if (url.isEmpty || url.length > maxUrlChars) return false;
    if (_hasUnsafePath(url)) return false;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https') return false;
    // P3-2（v2.8.6 审计）：白名单此前只比较主机名不带端口，
    // `https://gitee.com:9999/...` 会被判定为作者仓路径放行（首跳
    // isAllowedApkUrl 的 startsWith 前缀天然挡住带端口 URL，此洞仅在
    // 重定向逐跳分支暴露）。作为纵深防御最后一环，强制端口必须为 443
    // （Uri.port 在未显式写端口时按 scheme 返回 443，显式 :443 也放行）。
    if (uri.port != 443) return false;
    return isAllowedHost(uri.host);
  }

  /// 路径是否含「跳段」形态（P3-1，v3.2.6 审计）。
  ///
  /// 旧实现的「历史精确前缀」分支在**任何结构校验之前**直接 `startsWith` 放行，
  /// 只额外要求末段以 `.apk` 结尾，于是下列两条都命中前缀（报告探针实测均为 true）：
  /// - `.../releases/download/../../../attacker/repo/raw/v1/x.apk`
  /// - `.../releases/download/..%2f..%2fattacker/repo/raw/x.apk`
  /// [isAllowedRedirectTarget] 的 `/jason1012/` 前缀同理。主机仍被锁在 gitee.com、
  /// 清单还须过 ECDSA 验签、下载后还要过 `apkSha256`，故这是**纵深防御缺口**而非
  /// 可直接利用的漏洞；但 `isAllowedApkUrl` 的承诺是「锁定 owner + repo + 路径」，
  /// 只在新仓模式分支成立并不够。这里把前缀列表退回「兼容别名」，统一先做结构净化。
  ///
  /// ⚠️ 必须检查**原始字符串里的路径**：`Uri.parse` 会按 RFC 3986 消解 `.` / `..`
  /// 段（`.../download/../../../attacker/x.apk` 解析后 path 已是 `/jason1012/attacker/x.apk`），
  /// 读 `uri.path` 等于把穿越痕迹提前抹掉——首版实现正是因此漏判。
  ///
  /// 拒绝形态：`.` / `..` 段、中间空段（`//`）、段内解码后含 `/` 或 `\`（`%2f`
  /// `%5c` `%2e%2e` 等）、反斜杠、NUL。末尾单个斜杠与百分号编码的普通字符
  /// （如中文附件名）放行——Gitee 附件的真实 302 落点不能被误杀。
  static bool _hasUnsafePath(String url) {
    final raw = _rawPathOf(url);
    if (raw == null) return true;
    if (raw.isEmpty) return false;
    if (raw.contains('\\') || raw.contains('\u0000')) return true;
    final segs = raw.split('/');
    for (var i = 0; i < segs.length; i++) {
      final s = segs[i];
      if (s.isEmpty) {
        // 允许开头的根斜杠与唯一的结尾斜杠，其余空段即 `//`。
        final root = i == 0;
        final trailing = i == segs.length - 1 && i > 0;
        if (root || trailing) continue;
        return true;
      }
      String dec;
      try {
        dec = Uri.decodeComponent(s);
      } catch (_) {
        return true; // 非法百分号编码
      }
      if (dec == '.' || dec == '..') return true;
      if (dec.contains('/') || dec.contains('\\')) return true;
      if (dec.contains('\u0000')) return true;
    }
    return false;
  }

  /// 取 URL **原始**（未归一化）路径部分：`scheme://authority` 之后、`?` / `#` 之前。
  /// 无法识别 scheme://authority 形态时返回 null（调用方按不安全处理）。
  static String? _rawPathOf(String url) {
    final i = url.indexOf('://');
    if (i <= 0) return null;
    var rest = url.substring(i + 3);
    final q = rest.indexOf(RegExp(r'[?#]'));
    if (q >= 0) rest = rest.substring(0, q);
    final slash = rest.indexOf('/');
    if (slash < 0) return ''; // 只有主机，无路径
    return rest.substring(slash);
  }

  /// APK 直链（首跳）是否允许：在主机白名单之上，额外要求落在作者发布仓的
  /// `releases/download/` 路径下（L-02）。
  ///
  /// P1-A（v3.2.4 审计）：旧实现只认 [apkUrlPrefixes] 的精确前缀，换仓后
  /// 「客户端先升级才能接受新仓、升级又只能从新仓下载」形成死锁。改为模式校验：
  /// 历史仓仍走精确前缀（零回归），未来仓按 `owner / 发布仓名 / releases / download
  /// / tag / xxx.apk` 六段结构判定；签名校验在 [UpdateChecker.check] 之前已完成，
  /// 故放宽的只有「仓序号」这一配额驱动的维度，owner / host / 路径结构仍锁定。
  static bool isAllowedApkUrl(String url) {
    if (!_isHttpsAllowedHost(url)) return false;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.pathSegments.isEmpty) return false;
    // P1-A：历史精确前缀此前只比 startsWith，把 `.../releases/download/v1/a.txt`
    // 也当成合法 APK 直链。无论走前缀还是模式分支，都要求末段是 .apk。
    if (!uri.pathSegments.last.toLowerCase().endsWith('.apk')) return false;
    if (apkUrlPrefixes.any(url.startsWith)) return true;
    if (uri.host != 'gitee.com') return false;
    final seg = uri.pathSegments;
    if (seg.length != 6 || !_isAuthorReleaseRepo(seg)) return false;
    if (seg[2] != 'releases' || seg[3] != 'download') return false;
    if (seg[4].isEmpty || seg[4].length > 64 || !_pathSegmentRe.hasMatch(seg[4])) {
      return false;
    }
    final file = seg[5];
    return file.isNotEmpty &&
        file.length <= 128 &&
        file.toLowerCase().endsWith('.apk');
  }

  /// 路径前两段必须是作者账号 + 发布仓命名形态。
  static bool _isAuthorReleaseRepo(List<String> seg) =>
      seg.length >= 2 &&
      seg[0] == _authorGiteeOwner &&
      _releaseRepoRe.hasMatch(seg[1]);

  /// 重定向目标是否允许（L-02 / F-14）。
  ///
  /// 实测 Gitee 的跳转链为
  /// `gitee.com/<owner>/<repo>/releases/download/...`
  ///   → `gitee.com/<owner>/<repo>/attach_files/<id>/download/...`
  ///   → `foruda.gitee.com/attach_file/<id>/...?token=...`
  ///
  /// F-14 修复：原实现是「逐跳只校验 https + 主机白名单」，而主机白名单比 APK 前缀
  /// 白名单宽得多（还含 github.com / githubusercontent.com）——只要首跳落在作者仓、
  /// 之后 302 到 github 上**任意仓库**的资产都放行，纵深防御在这里开了口子。
  /// 现在除了主机，还要求路径落在下面两类形态之一，其余一律拒绝：
  ///  1. 作者发布仓自身的路径（`/jason1012/...`，含 releases/download 与 attach_files）；
  ///  2. 对象存储附件的固定路径形态（`/attach_file(s)/...`，**且主机为 gitee 系**）。
  /// 这样「从作者 URL 跳到 github 任意仓库资产」这条链被彻底切断
  /// （APK 实际只在 Gitee，不影响正常下载）。
  static bool isAllowedRedirectTarget(String url) {
    if (!_isHttpsAllowedHost(url)) return false;
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    final path = uri.path;
    // 1) 作者发布仓路径（gitee.com/jason1012/... 下的 releases / attach_files）
    if (uri.host == 'gitee.com' && path.startsWith('/jason1012/')) return true;
    // 2) 附件对象存储直链（foruda.gitee.com/attach_file/... 等）。
    // P3-3：此前分支 2 只校验路径前缀、**不校验主机**，主机白名单内的任意主机
    // （github.com / githubusercontent.com）只要路径写成 `/attach_files/...` 即放行，
    // 等于给 F-14 的纵深防御留了个组合口子（`https://github.com/attach_files/...`）。
    // 实测附件 CDN 只会落在 gitee 系域（含 foruda.gitee.com 等子域），故一并限定主机。
    if (_isGiteeHost(uri.host) &&
        (path.startsWith('/attach_files/') || path.startsWith('/attach_file/'))) {
      return true;
    }
    return false;
  }

  /// 前缀是否真的「按路径段」命中：等于前缀本身，或以前缀 + `/` 开头。
  ///
  /// P3-1（v3.2.6 审计）：`'.../releasesXYZ'.startsWith('.../releases')` 为真，
  /// 于是作者账号下任意「releases 打头」的仓名都能冒充发布页。按段边界比较即可。
  static bool _matchesPathPrefix(String url, String prefix) =>
      url == prefix || url.startsWith('$prefix/');

  /// 主机是否属于 gitee 系（`gitee.com` 或其子域，如 `foruda.gitee.com`）。
  static bool _isGiteeHost(String host) {
    final h = host.toLowerCase();
    return h == 'gitee.com' || h.endsWith('.gitee.com');
  }

  /// 发行版页面是否允许外跳（L-04）。
  ///
  /// P1-A（v3.2.4 审计）：与 [isAllowedApkUrl] 同步放宽仓序号；仍只允许
  /// `gitee.com/jason1012/<发布仓>/releases` 与 `.../releases/tag/<tag>` 两种形态，
  /// 防止投毒清单把「浏览器下载」变成钓鱼外跳。
  static bool isAllowedReleaseUrl(String url) {
    if (!_isHttpsAllowedHost(url)) return false;
    // P3-1（v3.2.6 审计）：旧实现 `startsWith(prefix)` 让 `.../releasesXYZ/tag/v1`
    // 命中 `.../releases` 前缀（报告探针 RELEASE_TYPO = true）；改为「等于前缀」
    // 或「前缀 + /」才算命中，前缀列表仍保留为历史兼容。
    if (releaseUrlPrefixes.any((p) => _matchesPathPrefix(url, p))) return true;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host != 'gitee.com') return false;
    final seg = uri.pathSegments;
    if (!_isAuthorReleaseRepo(seg)) return false;
    if (seg.length == 3) return seg[2] == 'releases';
    return seg.length == 5 &&
        seg[2] == 'releases' &&
        seg[3] == 'tag' &&
        seg[4].isNotEmpty &&
        seg[4].length <= 64 &&
        _pathSegmentRe.hasMatch(seg[4]);
  }

  /// 更新说明截断（L-13）：超长直接截断到 [maxReleaseNotesChars]。
  static String clampReleaseNotes(String? raw) {
    if (raw == null || raw.isEmpty) return '';
    if (raw.length <= maxReleaseNotesChars) return raw;
    return raw.substring(0, maxReleaseNotesChars);
  }

  /// 通用短文本截断（版本号 / 标题等），超长截断到 [max]。
  static String clampShort(String? raw, {int max = maxVersionChars}) {
    if (raw == null || raw.isEmpty) return '';
    if (raw.length <= max) return raw;
    return raw.substring(0, max);
  }
}

/// 比较两个语义化版本号。
/// 返回 >0 表示 [b] 比 [a] 新（即 [a] 旧），<0 表示 [a] 更新，0 相等。
/// 支持 "2.1.2" 与 "v2.2.0" 混用（自动去 v 前缀），段数不足补 0。
///
/// ⚠️ 方向务必记牢：**a 越新，返回值越小**。判断「a 不早于 X」应写 `<= 0`
/// （见 [UpdatePolicy.requiresMandatorySignature]，F-01 曾在这里写反）。
///
/// S8 修复：按 semver 正确处理预发布版本。此前对每一段先截断非数字后缀再比，
/// 导致 "2.5.7-beta" 与 "2.5.7" 数值部分相同被判相等，装了 beta 的用户收不到
/// 同号正式版推送。现规则：数值段相同且一方带预发布后缀、另一方为正式版时，
/// **正式版更高**（预发布 < 正式版），符合 semver 2.0.0 规范。
int compareVersion(String a, String b) {
  List<int> parseVer(String v) => v
      .replaceAll(RegExp(r'^v'), '')
      .split('.')
      .map((s) {
        final digits = s.split(RegExp(r'[^0-9]')).first;
        return int.tryParse(digits.isEmpty ? '0' : digits) ?? 0;
      })
      .toList();
  final pa = parseVer(a);
  final pb = parseVer(b);
  final n = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < n; i++) {
    final la = i < pa.length ? pa[i] : 0;
    final lb = i < pb.length ? pb[i] : 0;
    if (la != lb) return lb.compareTo(la); // b 大则 >0
  }
  // 数值段完全相同：比较预发布后缀。semver 规定「带预发布的版本低于同号正式版」。
  final preA = prereleaseOf(a);
  final preB = prereleaseOf(b);
  if (preA == null && preB == null) return 0; // 均为正式版且数值相等
  if (preA == null) return -1; // a 是正式版（更高），b 是预发布 → a 更新 → <0
  if (preB == null) return 1; // b 是正式版（更高）→ b 更新 → >0
  return _comparePrerelease(preA, preB);
}

/// 提取版本串中的预发布后缀（不含前导 '-'），如 "2.5.7-beta" → "beta"；
/// 无预发布则返回 null（正式版）。
String? prereleaseOf(String v) {
  final cleaned = v.replaceAll(RegExp(r'^v'), '');
  final idx = cleaned.indexOf('-');
  if (idx < 0) return null;
  final p = cleaned.substring(idx + 1);
  return p.isEmpty ? null : p;
}

/// 按 semver 比较两段预发布标识符（点分、数字优先于字母、缺段者更低）。
int _comparePrerelease(String a, String b) {
  final aa = a.split('.');
  final bb = b.split('.');
  final n = aa.length > bb.length ? aa.length : bb.length;
  for (var i = 0; i < n; i++) {
    if (i >= aa.length) return -1; // a 较短 → a 更低
    if (i >= bb.length) return 1; // b 较短 → b 更低
    final x = aa[i];
    final y = bb[i];
    final xn = int.tryParse(x);
    final yn = int.tryParse(y);
    if (xn != null && yn != null) {
      if (xn != yn) return xn.compareTo(yn);
    } else if (xn != null) {
      return -1; // 数字标识符 < 字母标识符（semver）
    } else if (yn != null) {
      return 1;
    } else {
      if (x != y) return x.compareTo(y);
    }
  }
  return 0;
}
