from html import escape

from fastapi.responses import HTMLResponse


BASE_STYLE = """
  :root { color-scheme: light; --ink:#17213a; --muted:#5f6b7d; --line:#dce2ec;
    --brand:#1769e0; --soft:#eef5ff; --surface:#ffffff; }
  * { box-sizing:border-box; }
  body { margin:0; background:#f5f7fb; color:var(--ink); font-family:-apple-system,BlinkMacSystemFont,
    "Segoe UI","HarmonyOS Sans SC","PingFang SC","Microsoft YaHei",sans-serif; line-height:1.7; }
  header { background:linear-gradient(135deg,#0c58c7,#3586ee); color:#fff; }
  .hero { max-width:920px; margin:0 auto; padding:72px 24px 64px; }
  .eyebrow { margin:0 0 8px; font-size:14px; font-weight:700; letter-spacing:.08em; opacity:.82; }
  h1 { margin:0; font-size:clamp(34px,7vw,58px); line-height:1.15; }
  .lead { max-width:680px; margin:18px 0 0; font-size:18px; opacity:.92; }
  main { max-width:920px; margin:0 auto; padding:34px 24px 64px; }
  section { margin:0 0 22px; padding:26px; background:var(--surface); border:1px solid var(--line);
    border-radius:18px; box-shadow:0 10px 30px rgba(28,51,84,.06); }
  h2 { margin:0 0 10px; font-size:22px; line-height:1.4; }
  h3 { margin:20px 0 6px; font-size:17px; }
  p { margin:8px 0; }
  ul { margin:10px 0 0; padding-left:22px; }
  a { color:var(--brand); text-underline-offset:3px; }
  .cards { display:grid; grid-template-columns:repeat(3,1fr); gap:14px; margin-top:18px; }
  .card { padding:18px; background:var(--soft); border-radius:14px; }
  .card strong { display:block; margin-bottom:5px; }
  .meta { color:var(--muted); font-size:14px; }
  .actions { display:flex; flex-wrap:wrap; gap:12px; margin-top:24px; }
  .button { display:inline-block; padding:10px 18px; color:#fff; background:var(--brand); border-radius:999px;
    font-weight:700; text-decoration:none; }
  .button.secondary { color:var(--brand); background:#fff; border:1px solid rgba(23,105,224,.35); }
  footer { padding:24px; color:var(--muted); text-align:center; font-size:13px; }
  @media (max-width:700px) { .hero { padding-top:48px; } .cards { grid-template-columns:1fr; }
    section { padding:20px; border-radius:14px; } }
"""


def page(title: str, body: str) -> str:
    return f"""<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width,initial-scale=1">
  <meta name="robots" content="index,follow">
  <title>{escape(title)}</title>
  <style>{BASE_STYLE}</style>
</head>
<body>{body}</body>
</html>"""


def home_page(support_email: str) -> str:
    email = escape(support_email)
    return page("邮箱助手", f"""
<header><div class="hero">
  <p class="eyebrow">MAIL HELPER · HARMONYOS</p>
  <h1>邮箱助手</h1>
  <p class="lead">在一个简洁、安全的鸿蒙应用中管理 Gmail、Outlook、QQ 邮箱和 163 邮箱。</p>
</div></header>
<main>
  <section>
    <h2>统一管理多个邮箱</h2>
    <p>邮箱助手支持邮件收取、发送、搜索、星标、已读、归档、删除、附件缓存与新邮件通知。</p>
    <div class="cards">
      <div class="card"><strong>多账户</strong><span>集中管理不同服务商的邮箱账户。</span></div>
      <div class="card"><strong>安全授权</strong><span>Gmail 和 Outlook 使用 OAuth 2.0，不收集邮箱登录密码。</span></div>
      <div class="card"><strong>实时通知</strong><span>后台服务监听新邮件，并通过 HarmonyOS Push Kit 提醒用户。</span></div>
    </div>
  </section>
  <section>
    <h2>数据使用原则</h2>
    <ul>
      <li>仅在用户明确授权后访问邮箱。</li>
      <li>Gmail 收发及附件下载通过服务端安全转发；正文和附件不写入服务端数据库。</li>
      <li>OAuth Token 在服务端加密保存，不出售用户数据，也不用于广告。</li>
      <li>用户可以在应用中移除账户，也可以在邮箱服务商的账户页面撤销授权。</li>
    </ul>
    <div class="actions">
      <a class="button" href="/privacy">查看隐私权政策</a>
      <a class="button secondary" href="mailto:{email}">联系支持</a>
    </div>
  </section>
</main>
<footer>邮箱助手 · 联系邮箱：<a href="mailto:{email}">{email}</a></footer>
""")


def privacy_page(support_email: str) -> str:
    email = escape(support_email)
    return page("邮箱助手隐私权政策", f"""
<header><div class="hero">
  <p class="eyebrow">PRIVACY POLICY</p>
  <h1>邮箱助手隐私权政策</h1>
  <p class="lead">我们以最小必要原则处理邮箱数据，并向用户说明数据的用途、保存方式与控制方法。</p>
</div></header>
<main>
  <section>
    <p class="meta">更新日期：2026 年 10 月 13 日</p>
    <h2>1. 适用范围</h2>
    <p>本政策适用于“邮箱助手”鸿蒙应用及其用于 OAuth 授权、Gmail 邮件收发和附件转发、实时邮件监听和消息推送的配套服务。</p>

    <h2>2. 我们处理的数据</h2>
    <ul>
      <li><strong>账户信息：</strong>邮箱地址、邮箱服务商和用户主动设置的账户名称。</li>
      <li><strong>授权信息：</strong>Google 或 Microsoft 签发的 OAuth Access Token 与 Refresh Token。</li>
      <li><strong>通知元数据：</strong>新邮件 UID、发件人、主题及通知处理状态。实时通知服务不读取邮件正文或附件。</li>
      <li><strong>Gmail 邮件转发数据：</strong>当用户同步、发送邮件、下载附件或修改邮件状态时，服务端按请求处理相应邮件头、正文、内嵌图片、收件人和附件，通过加密连接返回客户端或提交给 Gmail。</li>
      <li><strong>设备推送信息：</strong>HarmonyOS Push Token、通知开关、静默时段和预览偏好。</li>
      <li><strong>运行信息：</strong>为保障服务可靠性所必需的错误状态和时间信息，不主动记录邮件正文或 OAuth Token。</li>
    </ul>

    <h2>3. 数据用途</h2>
    <p>上述数据仅用于完成用户请求的邮箱授权、令牌刷新、邮件同步和发送、附件下载、邮件状态修改、IMAP 新邮件监听、消息推送、账户管理和故障恢复，不用于广告、用户画像或数据出售。</p>

    <h2>4. 数据存储与安全</h2>
    <ul>
      <li>Refresh Token 和缓存的 Access Token 使用服务端密钥加密保存。</li>
      <li>客户端安装凭证以不可逆摘要形式保存在服务端。</li>
      <li>Gmail 正文与附件在请求期间经服务端内存处理，不写入服务端数据库或持久化文件；服务端仅保存必要的操作结果，供客户端在请求重试时恢复移动后的邮件 UID。</li>
      <li>服务通过 HTTPS 对外提供访问，并限制数据库和内部服务的公网暴露。</li>
      <li>任何互联网服务都无法保证绝对安全；我们会采取合理的技术与管理措施降低风险。</li>
    </ul>

    <h2>5. 数据共享</h2>
    <p>为实现用户选择的功能，数据可能在必要范围内传输给 Google、Microsoft 和华为 Push Kit，或由服务器及数据库基础设施提供商处理。我们不会向第三方出售个人数据。</p>

    <h2>6. 保存与删除</h2>
    <p>邮箱账户及其加密授权信息会保留至用户在应用中移除该账户。移除账户时，服务端会删除与该账户关联的授权信息和推送记录。用户还可以在 Google 或 Microsoft 的账户安全页面撤销授权。</p>

    <h2>7. 用户权利与选择</h2>
    <ul>
      <li>关闭新邮件通知或隐藏通知中的发件人与主题。</li>
      <li>在应用中删除已接入的邮箱账户。</li>
      <li>在邮箱服务商的授权管理页面撤销邮箱助手权限。</li>
      <li>通过下方联系邮箱申请查询或删除相关数据。</li>
    </ul>

    <h2>8. Google API 数据</h2>
    <p>邮箱助手对从 Google API 获取的信息的使用和传输将遵守
      <a href="https://developers.google.com/terms/api-services-user-data-policy" rel="noopener">Google API Services User Data Policy</a>，
      包括其中的 Limited Use 要求。</p>

    <h2>9. 政策更新</h2>
    <p>如数据处理方式发生重要变化，我们会更新本页面并调整生效日期。</p>

    <h2>10. 联系我们</h2>
    <p>如对本政策或数据处理有疑问，请联系：<a href="mailto:{email}">{email}</a></p>
    <div class="actions"><a class="button secondary" href="/">返回应用首页</a></div>
  </section>
</main>
<footer>邮箱助手隐私权政策</footer>
""")


def html_response(content: str) -> HTMLResponse:
    return HTMLResponse(
        content=content,
        headers={
            "Cache-Control": "public, max-age=300",
            "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; "
            "img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
            "Referrer-Policy": "no-referrer",
            "X-Content-Type-Options": "nosniff",
            "X-Frame-Options": "DENY",
        },
    )
