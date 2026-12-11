// Вебхук Telegram-бота. Отвечает на /start и открывает Mini App.
// Ссылка-приглашение: https://t.me/<бот>?start=<код>  -> Mini App откроется с ?code=<код>.
// Ссылка на вишлист: https://t.me/<бот>?start=w_<токен>  -> Mini App откроется с ?w=<токен>.
// Секреты: BOT_TOKEN, WEBHOOK_SECRET, APP_URL (адрес на GitHub Pages).
// SUPABASE_URL и SUPABASE_SERVICE_ROLE_KEY Supabase подставляет сам: нужны, чтобы узнать имя владельца вишлиста.

async function wishOwner(token: string): Promise<string | null> {
  try {
    const base = Deno.env.get("SUPABASE_URL"), key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    if (!base || !key) return null;
    const r = await fetch(`${base}/rest/v1/wish_shares?token=eq.${encodeURIComponent(token)}&select=owner:members(name)`, {
      headers: { apikey: key, Authorization: `Bearer ${key}` },
    });
    const rows = await r.json();
    if (!Array.isArray(rows) || !rows.length) return "";
    return String(rows[0]?.owner?.name || "").split(/\s+/)[0] || "";
  } catch {
    return null;
  }
}

Deno.serve(async (req) => {
  const BOT_TOKEN = Deno.env.get("BOT_TOKEN")!;
  const WEBHOOK_SECRET = Deno.env.get("WEBHOOK_SECRET")!;
  const APP_URL = Deno.env.get("APP_URL")!;

  if (req.headers.get("x-telegram-bot-api-secret-token") !== WEBHOOK_SECRET) {
    return new Response("forbidden", { status: 401 });
  }

  const update = await req.json().catch(() => null);
  const msg = update?.message;
  if (!msg?.text || msg.chat?.type !== "private") return new Response("ok");

  const text: string = msg.text.trim();
  let reply = "";
  let url = APP_URL;
  let button = "Открыть «На двоих»";

  if (text.startsWith("/start")) {
    const code = text.split(/\s+/)[1];
    const wish = code && /^w_([a-z0-9]{6,32})$/i.exec(code);
    if (wish) {
      const owner = await wishOwner(wish[1]);
      if (owner === "") {
        reply = "Эта ссылка на вишлист больше не работает. Попросите прислать новую.";
      } else {
        url = `${APP_URL}?w=${encodeURIComponent(wish[1])}`;
        reply = (owner ? `🎁 ${owner} поделился(ась) с вами своим вишлистом.` : "🎁 С вами поделились вишлистом.") +
          `\n\nВыберите подарок: ${owner || "владелец"} не узнает, кто что выбрал. Другие гости увидят, что подарок занят, и не купят его второй раз.`;
        button = owner ? `Открыть вишлист: ${owner}` : "Открыть вишлист";
      }
    } else if (code && /^[a-z0-9]{6,32}$/i.test(code)) {
      url = `${APP_URL}?code=${encodeURIComponent(code)}`;
      reply = "Вас пригласили в «На двоих». Нажмите кнопку, чтобы присоединиться.";
    } else {
      reply = "«На двоих» — общие задачи, календарь и вишлист для пары. Нажмите кнопку, чтобы открыть.";
    }
  } else {
    reply = "Откройте «На двоих» кнопкой ниже.";
  }

  await fetch(`https://api.telegram.org/bot${BOT_TOKEN}/sendMessage`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      chat_id: msg.chat.id,
      text: reply,
      reply_markup: { inline_keyboard: [[{ text: button, web_app: { url } }]] },
    }),
  });

  return new Response("ok");
});
