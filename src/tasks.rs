use crate::crypto::{aes_ecb_decrypt, md5_hex, sha256_hex};
use crate::ctyun::{jstr, CtYunClient, BASE, UA};
use base64::Engine as _;
use rand::Rng;
use rsa::pkcs8::DecodePublicKey;
use rsa::{Pkcs1v15Encrypt, RsaPublicKey};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::OnceLock;

/// 网关配置缓存：eaiSysInfo 的 SSO 公钥/域名是静态的，境内线路常需 2 秒且偶发超时。
/// 成功获取一次后全局复用，避免每次 Token 中心/AI 对话都重新请求这一不稳定环节。
static GATEWAY_CACHE: OnceLock<Value> = OnceLock::new();

/// Token 中心数据缓存：account_id -> (完整响应, 拉取时间戳秒)。
/// TTL 内直接返回，彻底避免每次进页面都走一遍慢且易失败的 SSO 全链路。
static TOKEN_CACHE: OnceLock<tokio::sync::RwLock<HashMap<String, (Value, i64)>>> = OnceLock::new();
pub fn token_cache() -> &'static tokio::sync::RwLock<HashMap<String, (Value, i64)>> {
    TOKEN_CACHE.get_or_init(|| tokio::sync::RwLock::new(HashMap::new()))
}
const TOKEN_CACHE_TTL: i64 = 300; // 5 分钟

const PRESET_MESSAGES: &[&str] = &[
    "你好，请简单介绍一下你自己",
    "今天有什么值得关注的新闻吗",
    "请给我讲一个简短的笑话",
    "帮我写一句励志的座右铭",
    "天翼云电脑有哪些实用功能",
];

fn strip_pkcs7(data: &[u8]) -> Vec<u8> {
    if data.is_empty() { return data.to_vec(); }
    let pad = *data.last().unwrap() as usize;
    if pad == 0 || pad > 16 || pad > data.len() { return data.to_vec(); }
    if data[data.len() - pad..].iter().all(|b| *b as usize == pad) {
        data[..data.len() - pad].to_vec()
    } else {
        data.to_vec()
    }
}

fn random_string(len: usize) -> String {
    const CHARS: &[u8] = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    let mut rng = rand::rngs::OsRng;
    (0..len).map(|_| CHARS[rng.gen_range(0..CHARS.len())] as char).collect()
}

/// 天翼云 CAS SSO：拿到云智助手(eaichat) 的 YL-Token / YL-Ssid / sessionKey。
/// AI 对话、Token 中心签到共用这一步。
pub async fn sso_eaichat(client: &mut CtYunClient) -> Result<(String, String, String, String, String), String> {
    client.ensure_login().await?;

    // 1. 网关配置：优先用全局缓存（静态公钥，境内线路慢且偶发超时），无缓存才请求+重试。
    let gateway = if let Some(g) = GATEWAY_CACHE.get() {
        g.clone()
    } else {
        let mut last_err = String::new();
        let mut fetched: Option<Value> = None;
        for attempt in 0..3 {
            if attempt > 0 {
                tokio::time::sleep(std::time::Duration::from_millis(500 * attempt)).await;
            }
            match client.http
                .get("https://gwyilian.ctyun.cn/server/eaiSysInfo")
                .header("User-Agent", UA)
                .send().await
            {
                Ok(resp) => match resp.json::<Value>().await {
                    Ok(sys) => {
                        let raw = jstr(&sys, "data");
                        if let Some(raw_bytes) = decode_base64_loose(&raw) {
                            if let Ok(decrypted) = aes_ecb_decrypt(b"chinatelecom@cnn", &raw_bytes) {
                                if let Ok(g) = serde_json::from_slice::<Value>(&strip_pkcs7(&decrypted)) {
                                    fetched = Some(g);
                                    break;
                                }
                            }
                        }
                        last_err = "网关配置解码失败".into();
                    }
                    Err(e) => last_err = format!("网关配置解析失败: {}", e),
                },
                Err(e) => last_err = format!("获取网关配置失败: {}", e),
            }
        }
        let g = fetched.ok_or_else(|| last_err)?;
        let _ = GATEWAY_CACHE.set(g.clone());
        g
    };
    let sso = gateway.get("sso").unwrap_or(&Value::Null);
    let ssopk = jstr(sso, "ssopk");
    let ssopkid = jstr(sso, "ssopkid");
    if ssopk.is_empty() {
        return Err("未能从网关提取到有效的 SSO RSA 公钥".into());
    }

    // 2. Obtain a CAS service ticket, renewing credentials once on 40010.
    let service = "https://eaichat.ctyun.cn:443/chat/#/aichat";
    let mut ticket = String::new();
    for force_renew in [false, true] {
        if force_renew {
            let _ = client.renew_session().await;
        }
        let resp = client.http
            .get(format!("{}/api/auth/client/getTicket", BASE))
            .headers(client.signed_headers(false))
            .query(&[("service", service)])
            .send().await.map_err(|e| e.to_string())?;
        let json: Value = resp.json().await.map_err(|e| e.to_string())?;
        ticket = jstr(json.get("data").unwrap_or(&Value::Null), "ticket");
        if !ticket.is_empty() { break; }
    }
    if ticket.is_empty() {
        return Err("获取 CAS Ticket 失败".into());
    }

    // 3. RSA-PKCS1 v1.5 encrypt a random client key and exchange it for a session key.
    let client_key = random_string(16);
    let pem = format_public_key_pem(&ssopk);
    let public_key = RsaPublicKey::from_public_key_pem(&pem)
        .map_err(|e| format!("SSO 公钥解析失败: {}", e))?;
    let encrypted_key = public_key
        .encrypt(&mut rand::rngs::OsRng, Pkcs1v15Encrypt, client_key.as_bytes())
        .map_err(|e| format!("客户端密钥加密失败: {}", e))?;

    // 官方主 JS 的 SSO 请求带 jwtType=3，服务端才会下发 data.jwt。
    // 这个 jwt 是 platform/cp 系列接口需要的 Bearer 授权令牌（缺它返回 401 Jwt is missing）。
    let form = [
        ("loginType", "iamTicket"),
        ("clientId", "eaiapp"),
        ("iamTicket", ticket.as_str()),
        ("jwtType", "3"),
        ("redirectUri", service),
        ("clientKey", &hex::encode(&encrypted_key)),
        ("clientKeyId", &ssopkid),
    ];
    let auth_resp = client.http
        .post("https://eaichat.ctyun.cn/sso/login/v2/iam/ticketAuthorize")
        .header("User-Agent", UA)
        .header("Referer", "https://eaichat.ctyun.cn/chat/")
        .form(&form)
        .send().await.map_err(|e| e.to_string())?;

    let mut yl_token = String::new();
    let mut yl_ssid = String::new();
    let mut cookie_pairs: Vec<String> = Vec::new();
    for cookie in auth_resp.headers().get_all("set-cookie").iter() {
        if let Ok(text) = cookie.to_str() {
            // 取 set-cookie 的第一个 name=value（分号前），去重后拼成完整 Cookie 头。
            if let Some(first) = text.split(';').next() {
                let first = first.trim();
                if !first.is_empty() && !cookie_pairs.iter().any(|c| c.split('=').next() == first.split('=').next()) {
                    cookie_pairs.push(first.to_string());
                }
            }
            for part in text.split(';') {
                let part = part.trim();
                if let Some(v) = part.strip_prefix("YL-Token=") { yl_token = v.to_string(); }
                if let Some(v) = part.strip_prefix("YL-Ssid=") { yl_ssid = v.to_string(); }
            }
        }
    }
    let cookie_header = cookie_pairs.join("; ");
    if let Some(v) = auth_resp.headers().get("yl-authorization") {
        if yl_token.is_empty() { yl_token = v.to_str().unwrap_or("").to_string(); }
    }

    let auth_json: Value = auth_resp.json().await.map_err(|e| e.to_string())?;
    if jnum(&auth_json, "resultCode") != 0 {
        return Err(format!("SSO 鉴权失败: {}", jstr(&auth_json, "resultMsg")));
    }
    let auth_data = auth_json.get("data").unwrap_or(&Value::Null);
    // 前端 SSO 成功后用 data.jwt 设置 Bearer 授权（Gl(o.data.data.jwt)），
    // platform/cp 系列接口需要它，缺了会返回 401 Jwt is missing。
    let jwt = jstr(auth_data, "jwt");
    let session_key_enc = jstr(auth_data, "sessionKey");
    let sk_bytes = decode_base64_loose(&session_key_enc)
        .ok_or_else(|| "sessionKey base64 解码失败".to_string())?;
    let sk_raw = aes_ecb_decrypt(client_key.as_bytes(), &sk_bytes)?;
    let sk = String::from_utf8(strip_pkcs7(&sk_raw)).map_err(|e| e.to_string())?;

    Ok((yl_token, yl_ssid, sk, jwt, cookie_header))
}

/// 生成云智助手 API 的签名头（对齐官方 Ze()）。
/// 签名 = SHA256(`${params按key排序拼}&${sk}&${ts}&${rnd}`)
pub fn ai_signed_headers(token: &str, sk: &str, cookie: &str, params: &[(&str, &str)]) -> reqwest::header::HeaderMap {
    let mut h = reqwest::header::HeaderMap::new();
    use reqwest::header::HeaderValue;
    let mut ps: Vec<(&str, &str)> = params.to_vec();
    ps.sort_by(|a, b| a.0.cmp(b.0));
    let params_str = ps.iter().map(|(k, v)| format!("{}={}", k, v)).collect::<Vec<_>>().join("&");
    let ts = chrono::Utc::now().timestamp_millis().to_string();
    let rnd = random_string(8);
    // 对齐官方 Ze()：参数串为空时不能带前导 &，否则签名错误导致无参接口全部 401。
    // 官方：`${r?r+"&":""}${sk}&${ts}&${rnd}`
    let sign = if params_str.is_empty() {
        sha256_hex(format!("{}&{}&{}", sk, ts, rnd))
    } else {
        sha256_hex(format!("{}&{}&{}&{}", params_str, sk, ts, rnd))
    };
    let trace = uuid::Uuid::new_v4().to_string();
    let _ = h.insert("User-Agent", HeaderValue::from_static(UA));
    let _ = h.insert("Referer", HeaderValue::from_static("https://eaichat.ctyun.cn/chat/"));
    let _ = h.insert("Origin", HeaderValue::from_static("https://eaichat.ctyun.cn"));
    let _ = h.insert("Cookie", HeaderValue::from_str(cookie).unwrap_or_else(|_| HeaderValue::from_static("")));
    let _ = h.insert("YL-Authorization", HeaderValue::from_str(token).unwrap_or_else(|_| HeaderValue::from_static("")));
    let _ = h.insert("x-client-trace-id", HeaderValue::from_str(&trace).unwrap_or_else(|_| HeaderValue::from_static("")));
    let _ = h.insert("x-eai-source", HeaderValue::from_static("web-eai"));
    let _ = h.insert("x-eai-version", HeaderValue::from_static("203000005"));
    let _ = h.insert("YL-Main-Version", HeaderValue::from_static("203000005"));
    let _ = h.insert("YL-Product-Id", HeaderValue::from_static("5"));
    let _ = h.insert("Web-Signature", HeaderValue::from_str(&sign).unwrap_or_else(|_| HeaderValue::from_static("")));
    let _ = h.insert("Web-Random", HeaderValue::from_str(&rnd).unwrap_or_else(|_| HeaderValue::from_static("")));
    let _ = h.insert("Web-Timestamp", HeaderValue::from_str(&ts).unwrap_or_else(|_| HeaderValue::from_static("")));
    h
}


/// platform/cp 系列接口需要 Bearer 格式授权 + 租户头，单独构造。
fn ai_platform_headers(token: &str, sk: &str, jwt: &str, cookie: &str, tenant_id: &str, params: &[(&str, &str)]) -> reqwest::header::HeaderMap {
    let mut h = ai_signed_headers(token, sk, cookie, params);
    use reqwest::header::HeaderValue;
    let bearer = format!("Bearer {}", jwt);
    // 前端 handleRequestHeader + Gl()：YL-Authorization 为 Bearer jwt
    let _ = h.insert("YL-Authorization", HeaderValue::from_str(&bearer).unwrap_or_else(|_| HeaderValue::from_static("")));
    // 标准 Authorization 头也带上（部分网关校验这个而非 YL-）
    let _ = h.insert("Authorization", HeaderValue::from_str(&bearer).unwrap_or_else(|_| HeaderValue::from_static("")));
    let _ = h.insert("x-eai-tenant-id", HeaderValue::from_str(tenant_id).unwrap_or_else(|_| HeaderValue::from_static("")));
    let _ = h.insert("x-eai-mode", HeaderValue::from_static("eai"));
    let _ = h.insert("x-eai-xuid", HeaderValue::from_str(tenant_id).unwrap_or_else(|_| HeaderValue::from_static("")));
    h
}

/// 云智助手 Token 中心「连续签到领 token」：
/// 查 getTaskList 找 taskDefId=3001 的每日签到任务，可领则调 receivePointsV2。
/// 纯领取、零消耗。返回可读的结果摘要用于日志。
pub async fn sign_ai_token(client: &mut CtYunClient, yl_token: &str, sk: &str, jwt: &str, tenant_id: &str) -> Result<String, String> {
    // 用北京时间与官方活动日期一致（服务器为 UTC，Local 会差一天，导致跨天误判）。
    let today = crate::models::today_beijing();
    if client.account.stats.last_ai_token_sign_time == today {
        return Ok("今日已签到，跳过".into());
    }
    if yl_token.is_empty() {
        return Err("YL-Token 为空".into());
    }
    let base = "https://eaichat.ctyun.cn/ai/portal/wenc/v1/cp/mgr/api/openApi/marketing/api/userPoints";

    // 1. 任务列表
    let list_resp = client.http
        .get(format!("{}/getTaskList", base))
        .headers(ai_platform_headers(yl_token, sk, jwt, "", tenant_id, &[("displayTypes", "5")]))
        .query(&[("displayTypes", "5")])
        .send().await.map_err(|e| format!("获取Token任务列表失败: {}", e))?;
    let list_status = list_resp.status();
    let list_text = list_resp.text().await.map_err(|e| e.to_string())?;
    let list: Value = match serde_json::from_str(&list_text) {
        Ok(v) => v,
        Err(_) => {
            let dbg = format!("Token任务列表 HTTP={} body={}", list_status, list_text.chars().take(300).collect::<String>());
            client.log.log("Task", &dbg, "info", &client.account.name).await;
            return Err(dbg);
        }
    };

    // 兼容多种返回包裹：{data:{code,data:[...]}} / {code,data:{...}} / {data:[...]} / 直接数组
    // 实测 eaichat 返回双层 data：{"data":{"code":0,"data":[任务...]}}
    let mut tasks: Option<Vec<Value>> = None;
    if let Some(arr) = list.as_array() { tasks = Some(arr.clone()); }
    else {
        let d1 = list.get("data").unwrap_or(&list);
        if let Some(arr) = d1.as_array() { tasks = Some(arr.clone()); }
        else if let Some(d2) = d1.get("data") {
            if let Some(arr) = d2.as_array() { tasks = Some(arr.clone()); }
        }
        if tasks.is_none() {
            for key in ["list", "taskList", "records"] {
                if let Some(arr) = d1.get(key).and_then(Value::as_array) { tasks = Some(arr.clone()); break; }
                if let Some(d2) = d1.get("data") {
                    if let Some(arr) = d2.get(key).and_then(Value::as_array) { tasks = Some(arr.clone()); break; }
                }
            }
        }
    }
    let tasks = tasks.ok_or_else(|| format!("任务列表结构未识别: {}", list.to_string().chars().take(200).collect::<String>()))?;

    let sign = tasks.iter().find(|t| jnum(t, "taskDefId") == 3001 || jstr(t, "taskDefId").trim() == "3001" || jstr(t, "taskDefName").contains("签到") || jstr(t, "name").contains("签到"));
    let sign = sign.ok_or_else(|| "Token任务中未找到每日签到(taskDefId=3001)".to_string())?;
    let progress = jnum(sign, "currentProgress");
    let can_receive = sign.get("canReceive").and_then(Value::as_bool).unwrap_or(false);
    let status = jnum(sign, "status");
    if !can_receive {
        // 从奖励表里取今日/当前天数 reachable 的数额，仅用于日志展示
        return Ok(format!("签到任务当前不可领取(status={},progress={})", status, progress));
    }

    // 2. 领取
    let prog_str = progress.to_string();
    let claim: Value = client.http
        .get(format!("{}/receivePointsV2", base))
        .headers(ai_platform_headers(yl_token, sk, jwt, "", tenant_id, &[("taskDefId", "3001"), ("progress", &prog_str)]))
        .query(&[("taskDefId", "3001"), ("progress", &prog_str)])
        .send().await.map_err(|e| format!("签到领取失败: {}", e))?
        .json().await.map_err(|e| e.to_string())?;
    let ok = claim.get("data").and_then(|d| d.as_bool())
        .or_else(|| claim.get("success").and_then(Value::as_bool))
        .unwrap_or(jnum(&claim, "code") == 0);
    let msg = jstr(&claim, "msg");
    if !ok {
        return Err(format!("签到领取未成功: {}", if msg.is_empty() { claim.to_string().chars().take(200).collect() } else { msg }));
    }

    // 3. 记录去重（保存配置）
    client.account.stats.last_ai_token_sign_time = today.clone();
    {
        let mut cfg = client.store.config.write().unwrap_or_else(|e| e.into_inner());
        if let Some(acc) = cfg.accounts.iter_mut().find(|a| a.id == client.account.id) {
            acc.stats.last_ai_token_sign_time = today.clone();
        }
        drop(cfg);
        client.store.save();
    }
    Ok(format!("签到成功(progress={})", progress))
}

/// Full native AI-chat task: gateway config -> CAS ticket -> SSO -> chat completion.
/// 同时复用固定会话(conversation_id)并顺带完成 Token 中心签到。
pub async fn run_ai_chat(client: &mut CtYunClient) -> Result<String, String> {
    // SSO 一次，AI 对话与签到共用凭据
    let (yl_token, yl_ssid, sk, jwt, _cookie) = sso_eaichat(client).await?;
    let tenant_id_for_sign = jstr(client.account.saved_login_info.as_ref().unwrap_or(&Value::Null), "tenantId");

    // 顺带签到领 token（失败不影响 AI 对话主流程）
    let sign_result = match sign_ai_token(client, &yl_token, &sk, &jwt, &tenant_id_for_sign).await {
        Ok(s) => s,
        Err(e) => format!("签到失败: {}", e),
    };

    // 4. Send the chat completion request with the signed headers.
    let prompt = PRESET_MESSAGES[rand::thread_rng().gen_range(0..PRESET_MESSAGES.len())];
    let mut body = json!({
        "key_model": "telechat",
        "messages": [{ "role": "user", "content": prompt }],
        "stream": false,
        "client_retry": true,
        "web_search": false
    });
    // 固定会话：带上持久化的 conversation_id，复用同一会话而不是每天新建。
    if !client.account.ai_conversation_id.is_empty() {
        body["conversation_id"] = json!(client.account.ai_conversation_id);
    }
    let body_str = body.to_string();
    let ts = chrono::Utc::now().timestamp_millis().to_string();
    let rnd = random_string(8);
    let signature = sha256_hex(format!("{}&{}&{}&{}", md5_hex(&body_str), sk, ts, rnd));
    let trace_id = uuid::Uuid::new_v4().to_string();

    let resp = client.http
        .post("https://eaichat.ctyun.cn/ai/portal/v3/openai/chat/completions")
        .header("Content-Type", "application/json")
        .header("Cookie", format!("YL-Token={}; YL-Ssid={}", yl_token, yl_ssid))
        .header("YL-Authorization", &yl_token)
        .header("User-Agent", UA)
        .header("Referer", "https://eaichat.ctyun.cn/chat/")
        .header("Origin", "https://eaichat.ctyun.cn")
        .header("x-client-trace-id", trace_id)
        .header("x-eai-source", "web-eai")
        .header("x-eai-version", "202060305")
        .header("YL-Main-Version", "202060305")
        .header("YL-Product-Id", "5")
        .header("Web-Signature", signature)
        .header("Web-Random", &rnd)
        .header("Web-Timestamp", &ts)
        .body(body_str)
        .send().await.map_err(|e| e.to_string())?;
    if !resp.status().is_success() {
        return Err(format!("AI 对话接口异常 (HTTP {})", resp.status()));
    }

    // 从响应头 / 响应体中提取服务端下发的 conversation_id，持久化以实现会话固定。
    let mut conv_id = client.account.ai_conversation_id.clone();
    if conv_id.is_empty() {
        for name in ["conversation_id", "conversation-id", "x-conversation-id"] {
            if let Some(v) = resp.headers().get(name) {
                if let Ok(s) = v.to_str() { if !s.is_empty() { conv_id = s.to_string(); break; } }
            }
        }
    }
    let text = resp.text().await.map_err(|e| e.to_string())?;
    if conv_id.is_empty() {
        // 响应是 SSE 风格：每行 `data:{...}`，即使 stream=false 也带 data: 前缀。
        // 逐行剥离 data: 前缀后解析，找 conversation_id。
        for line in text.lines() {
            let line = line.trim();
            let payload = line.strip_prefix("data:").unwrap_or(line).trim();
            if payload.is_empty() || payload == "[DONE]" { continue; }
            if let Ok(j) = serde_json::from_str::<Value>(payload) {
                conv_id = jstr(&j, "conversation_id");
                if conv_id.is_empty() { conv_id = jstr(&j, "conversationId"); }
                if conv_id.is_empty() {
                    if let Some(d) = j.get("data") {
                        conv_id = jstr(d, "conversation_id");
                        if conv_id.is_empty() { conv_id = jstr(d, "conversationId"); }
                    }
                }
                if !conv_id.is_empty() { break; }
            }
        }
    }
    // 首次对话拿到会话ID后保存，后续复用；避免每天新建对话。
    if !conv_id.is_empty() && conv_id != client.account.ai_conversation_id {
        let saved = conv_id.clone();
        client.account.ai_conversation_id = saved.clone();
        {
            let mut cfg = client.store.config.write().unwrap_or_else(|e| e.into_inner());
            if let Some(acc) = cfg.accounts.iter_mut().find(|a| a.id == client.account.id) {
                acc.ai_conversation_id = saved;
            }
            drop(cfg);
            client.store.save();
        }
    }
    let sess = if conv_id.is_empty() { "会话ID未下发" } else { "会话已固定" };
    Ok(format!("AI 对话已完成 ({} 字节响应, {}, {})", text.len(), sess, sign_result))
}

/// 拉取云智助手 Token 中心的完整信息：签到任务详情 + token 余额/用量。
/// 复用 SSO 凭据与签名，返回结构化 JSON 供前端展示。
async fn fetch_aitoken_info_uncached(client: &mut CtYunClient) -> Result<Value, String> {
    let (yl_token, _yl_ssid, sk, jwt, cookie_header) = sso_eaichat(client).await?;
    if yl_token.is_empty() { return Err("YL-Token 为空".into()); }
    let api_base = "https://eaichat.ctyun.cn/ai/portal/wenc/v1";
    let tenant_id = jstr(client.account.saved_login_info.as_ref().unwrap_or(&Value::Null), "tenantId");
    async fn mk(client: &CtYunClient, api_base: &str, token: &str, sk: &str, jwt: &str, cookie: &str, tenant: &str, platform: bool, path: &str, params: &[(&str, &str)]) -> Value {
        let url = format!("{}{}", api_base, path);
        let headers = if platform { ai_platform_headers(token, sk, jwt, cookie, tenant, params) } else { ai_signed_headers(token, sk, cookie, params) };
        let resp = client.http.get(&url)
            .headers(headers)
            .query(params)
            .send().await;
        match resp {
            Ok(r) => {
                let st = r.status().as_u16();
                let txt = r.text().await.unwrap_or_default();
                match serde_json::from_str::<Value>(&txt) {
                    Ok(v) => json!({"ok": st == 200, "status": st, "data": v}),
                    Err(_) => json!({"ok": false, "status": st, "raw": txt.chars().take(300).collect::<String>()}),
                }
            }
            Err(e) => json!({"ok": false, "error": e.to_string()}),
        }
    }

    // 1. 签到任务详情
    let task_raw = mk(client, api_base, &yl_token, &sk, &jwt, &cookie_header, &tenant_id, false, "/cp/mgr/api/openApi/marketing/api/userPoints/getTaskList", &[("displayTypes", "5")]).await;
    let mut sign_info = json!({"available": false});
    if task_raw.get("ok").and_then(Value::as_bool).unwrap_or(false) {
        let d = task_raw.get("data").unwrap_or(&Value::Null);
        let d1 = d.get("data").unwrap_or(d);
        let arr = d1.get("data").and_then(Value::as_array)
            .or_else(|| d1.as_array());
        if let Some(tasks) = arr {
            if let Some(t) = tasks.iter().find(|t| jnum(t, "taskDefId") == 3001 || jstr(t, "taskDefId").trim() == "3001") {
                let total = jnum(t, "totalProgress");
                let current = jnum(t, "currentProgress");
                let map = t.get("receiveProgressMap").and_then(Value::as_object);
                let pts = t.get("receiveProgressPoints").and_then(Value::as_object);
                let mut days = Vec::new();
                for d in 1..=total.max(0) {
                    let k = d.to_string();
                    let claimed = map.and_then(|m| m.get(&k)).and_then(Value::as_i64).unwrap_or(0) > 0;
                    let reward = pts.and_then(|p| p.get(&k)).and_then(|v| v.get("600")).and_then(Value::as_i64).unwrap_or(0);
                    days.push(json!({"day": d, "claimed": claimed, "reward": reward, "is_today": d == current}));
                }
                sign_info = json!({
                    "available": true,
                    "name": jstr(t, "taskDefName"),
                    "current": current, "total": total,
                    "can_receive": t.get("canReceive").and_then(Value::as_bool).unwrap_or(false),
                    "days": days,
                });
            }
        }
    }

    // 2. token 余额/用量：平台版接口（gw 版需额外 source 参数，平台版更通用）
    let today = mk(client, api_base, &yl_token, &sk, &jwt, &cookie_header, &tenant_id, true, "/platform/cp/usage/todaySummary", &[]).await;
    // 余额汇总：试平台版 summry（注意官方拼写）与不同参数
    let summary = mk(client, api_base, &yl_token, &sk, &jwt, &cookie_header, &tenant_id, true, "/platform/cp/usage/summry", &[]).await;
    // 用量明细：v2 平台版
    let detail = mk(client, api_base, &yl_token, &sk, &jwt, &cookie_header, &tenant_id, true, "/platform/cp/usage/detailList", &[("pageIndex", "1"), ("pageSize", "10")]).await;
    // 套餐产品：平台版 token/prods
    let prods = mk(client, api_base, &yl_token, &sk, &jwt, &cookie_header, &tenant_id, true, "/platform/cp/token/prods", &[]).await;

    // 把今日 token 快照写回账号配置，供首页 KPI 直接读取（避免首页轮询实时调官方接口）。
    fn data_of(o: &Value) -> Option<&Value> {
        if o.get("resultCode").and_then(Value::as_i64) == Some(0) { return Some(o); }
        let d = o.get("data")?;
        if d.get("resultCode").and_then(Value::as_i64) == Some(0) { d.get("data") } else { None }
    }
    let added = data_of(&today).and_then(|d| d.get("addedTokens")).and_then(Value::as_i64).unwrap_or(0);
    let consumed = data_of(&today).and_then(|d| d.get("consumedTokens")).and_then(Value::as_i64).unwrap_or(0);
    let remain = data_of(&summary).and_then(|d| d.get("remainTokens")).and_then(Value::as_i64).unwrap_or(0);
    if added != 0 || consumed != 0 || remain != 0 {
        let today_str = crate::models::today_beijing();
        let acc_id = client.account.id.clone();
        {
            let mut cfg = client.store.config.write().unwrap_or_else(|e| e.into_inner());
            if let Some(acc) = cfg.accounts.iter_mut().find(|a| a.id == acc_id) {
                acc.stats.ai_token_date = today_str.clone();
                acc.stats.ai_token_added_today = added;
                acc.stats.ai_token_consumed_today = consumed;
                acc.stats.ai_token_remain = remain;
            }
            drop(cfg);
            client.store.save();
        }
        client.account.stats.ai_token_date = today_str;
        client.account.stats.ai_token_added_today = added;
        client.account.stats.ai_token_consumed_today = consumed;
        client.account.stats.ai_token_remain = remain;
    }

    Ok(json!({
        "sign": sign_info,
        "summary": summary,
        "today": today,
        "detail": detail,
        "prods": prods,
    }))
}

/// 真正执行 Token 签到领取：SSO -> 签到 -> 强制刷新快照。
/// 供「Token 签到」手动任务与调度兜底共用。
pub async fn claim_aitoken(client: &mut CtYunClient) -> Result<String, String> {
    let (yl_token, _yl_ssid, sk, jwt, _cookie) = sso_eaichat(client).await?;
    let tenant_id = jstr(client.account.saved_login_info.as_ref().unwrap_or(&Value::Null), "tenantId");
    let sign_msg = sign_ai_token(client, &yl_token, &sk, &jwt, &tenant_id).await?;
    // 领取后强制刷新信息（清缓存走真实拉取），更新余额/今日收支快照
    {
        let mut c = token_cache().write().await;
        c.remove(&client.account.id);
    }
    let _ = fetch_aitoken_info(client).await;
    Ok(sign_msg)
}

/// 带 TTL 缓存 + 失败降级的 Token 信息入口。
/// - 5 分钟内直接返回缓存（秒开，不再走慢且易失败的 SSO 链路）
/// - 拉取失败时若有旧缓存则返回旧数据并标记 stale，绝不直接报错中断页面
pub async fn fetch_aitoken_info(client: &mut CtYunClient) -> Result<Value, String> {
    let acc_id = client.account.id.clone();
    let now = chrono::Utc::now().timestamp();
    // 1. TTL 内直接返回缓存
    {
        let cache = token_cache().read().await;
        if let Some((data, ts)) = cache.get(&acc_id) {
            if now - *ts < TOKEN_CACHE_TTL {
                let mut d = data.clone();
                d["cached"] = json!(true);
                return Ok(d);
            }
        }
    }
    // 2. 真实拉取
    match fetch_aitoken_info_uncached(client).await {
        Ok(mut d) => {
            d["cached"] = json!(false);
            let mut cache = token_cache().write().await;
            cache.insert(acc_id, (d.clone(), now));
            Ok(d)
        }
        Err(e) => {
            // 3. 失败降级：有旧缓存就返回旧数据（标记 stale），避免整页加载失败
            let cache = token_cache().read().await;
            if let Some((data, _)) = cache.get(&acc_id) {
                let mut d = data.clone();
                d["cached"] = json!(true);
                d["stale"] = json!(true);
                d["staleReason"] = json!(e);
                return Ok(d);
            }
            Err(e)
        }
    }
}

fn jnum(v: &Value, key: &str) -> i64 {
    v.get(key).and_then(Value::as_i64).unwrap_or(0)
}

/// 宽松 base64 解码：先剔除所有空白字符，标准字母表解码失败后再尝试 URL-safe
/// 字母表。对齐上游 Node Buffer.from(x,'base64') 对空白/URL-safe 的宽容行为。
fn decode_base64_loose(input: &str) -> Option<Vec<u8>> {
    let compact: String = input.chars().filter(|c| !c.is_whitespace()).collect();
    if compact.is_empty() { return Some(Vec::new()); }
    if let Ok(v) = base64::engine::general_purpose::STANDARD.decode(&compact) {
        return Some(v);
    }
    base64::engine::general_purpose::URL_SAFE.decode(&compact).ok()
}

/// 把网关下发的单行 base64 DER 公钥按 64 字符折行，构造标准 PEM。
/// 上游 Node 用 OpenSSL 宽松解析单行 base64 无碍，但 Rust 的 rsa 0.9 底层
/// pem-rfc7468 严格要求每行不超过 64 字符，否则报 "PEM Base64 error:
/// invalid Base64 encoding"。真实 ssopk 为 216 字符单行，必须折行。
fn format_public_key_pem(ssopk: &str) -> String {
    let compact: String = ssopk.chars().filter(|c| !c.is_whitespace()).collect();
    let mut body = String::with_capacity(compact.len() + compact.len() / 64);
    for (i, ch) in compact.chars().enumerate() {
        if i > 0 && i % 64 == 0 {
            body.push('\n');
        }
        body.push(ch);
    }
    format!("-----BEGIN PUBLIC KEY-----\n{}\n-----END PUBLIC KEY-----", body)
}

#[cfg(test)]
mod pem_tests {
    use super::*;
    #[test]
    fn test_real_gateway_pem_folded() {
        // 真实网关下发的 ssopk（216 字符单行 base64），必须折行后才能被 rsa crate 解析。
        let ssopk = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCHaZ5BNp518C/OEOup76d/HXbg6nUGJWiLzMoy4Qg87izLG1dRJ6PIPawt3vGvLuVMG0x8cwPfUfUrfUO1w6e9luGbJLohWwlqBdB0znnmBi5FHWqnNmvigLDVNfOKjQ0NsHhf+6D/aF2RVx+axWPE6auX2iPsYgN8OCOhhfXZwwIDAQAB";
        let pem = format_public_key_pem(ssopk);
        rsa::RsaPublicKey::from_public_key_pem(&pem).expect("折行后公钥必须可解析");
        // 单行未折行时应失败，回归保护
        let bad = format!("-----BEGIN PUBLIC KEY-----\n{}\n-----END PUBLIC KEY-----", ssopk);
        assert!(rsa::RsaPublicKey::from_public_key_pem(&bad).is_err());
    }
}
