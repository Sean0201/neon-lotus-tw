# 專屬優惠碼系統 — 整合指南

> Date: 2026-12-14
> Files 已建立: `migrations/20261214_coupons.sql`, `coupon-engine.js`
> Files 要改: `index.html`, `cart.js`, `admin.html`

## 設計總覽

| 元件 | 角色 |
|---|---|
| `coupons` 表 | admin 管理,前台看不到(RLS 鎖死) |
| `validate_coupon()` RPC | 前台唯一的驗證入口,回傳 `{ok, discount_amount, reason}` |
| `increment_coupon_usage()` RPC | 建單後遞增 `times_used` |
| `coupon-engine.js` | 前端呼叫 RPC + 計算折抵 |
| `orders.coupon_code` + `orders.coupon_discount_amount` | 存歷史快照,報表用 |

**疊加規則**:套 coupon → **所有會員折扣(等級/生日/滿額/折抵金/品牌活動)全部停用**,跟特價品(is_promo)邏輯一致。只扣 `subtotal − coupon_discount = total`。

---

## Step 1:跑 migration

去 Supabase Dashboard → SQL Editor,把 `migrations/20261214_coupons.sql` 整個貼上去跑。跑完驗證:

```sql
-- 應該回 ok=t, discount=200, description=測試用...
select * from validate_coupon('TESTFIXED200', 2000);

-- 應該回 ok=f, reason=min_amount(未達 1500 門檻)
select * from validate_coupon('TESTFIXED200', 1000);

-- 應該回 ok=t, discount=150(1000 × 15%)
select * from validate_coupon('TEST15OFF', 1000);
```

**ADMIN_EMAIL 要跟 admin.html 的 `ADMIN_EMAILS` 對齊** — migration 內硬編碼 `nhkbee184@gmail.com`,如果你的 admin 清單有多個 email,把 policy 的 `=` 改成 `in (...)`:

```sql
with check (auth.jwt() ->> 'email' in ('nhkbee184@gmail.com', '其他@gmail.com'))
```

---

## Step 2:載入 coupon-engine.js

編輯 `index.html` 第 3421 行附近(discount-engine 的下方):

```html
<!-- discount-engine.js: ... -->
<script src="/discount-engine.js?v=3"></script>
<!-- coupon-engine.js: 專屬優惠碼(2026-12-14) — 跟 discount-engine 互斥 -->
<script src="/coupon-engine.js?v=1"></script>
```

---

## Step 3:cart.js 整合

### 3a. CartState 新增 coupon 狀態

找到 `const CartState = { ... }`(大約 line 60-120 區),新增:

```javascript
// ─── 優惠碼狀態(2026-12-14) ───
let _coupon = null;   // { code, discount_amount, description } 或 null

CartState.setCoupon = function (c) {
  _coupon = c && c.discount_amount > 0 ? { ...c } : null;
  if (typeof CartState._notifyListeners === 'function') CartState._notifyListeners();
};
CartState.getCoupon = function () {
  return _coupon ? { ..._coupon } : null;
};
CartState.clearCoupon = function () {
  _coupon = null;
  if (typeof CartState._notifyListeners === 'function') CartState._notifyListeners();
};
```

### 3b. 在 getDiscountResult() 攔截 coupon

找到 `CartState.getDiscountResult = function () { ... }`。在函式**最前面**插:

```javascript
// ─── 若套了 coupon,整個會員折扣 pipeline bypass ───
if (_coupon && _coupon.discount_amount > 0) {
  const allItems = _cart; // 或你現有的 items reference
  const subtotal = allItems.reduce((s, it) => s + (Number(it.unit_price) || 0) * (Number(it.quantity) || 0), 0);
  const couponDisc = Math.min(_coupon.discount_amount, subtotal);
  return {
    // 關掉所有會員機制
    tier_key: null, tier_rate: 1, tier_discount: 0,
    birthday_discount: 0, bulk_discount_total: 0,
    credit_balance: 0, credit_used: 0,
    floor_clamped: false, floor_rate: 1,
    brand_promo: null,
    // 保留原價 + coupon 折抵
    subtotal,
    coupon_discount: couponDisc,
    coupon_code: _coupon.code,
    coupon_description: _coupon.description,
    total_savings: couponDisc,
    final_subtotal: subtotal - couponDisc,
    groups: [{
      brand_id: null,
      items: allItems,
      promo_items: [],
      regular_subtotal: subtotal,
      promo_subtotal: 0,
      after_tier: subtotal,
      after_birthday: subtotal,
      after_bulk: subtotal - couponDisc,
      total: subtotal - couponDisc,
    }],
  };
}
// (以下保留你原本的 pipeline)
```

### 3c. 購物車 UI 新增優惠碼輸入框

找到 `renderCartContent()`(line ~1242),在 subtotal 區塊**上方**插入:

```javascript
const coupon = CartState.getCoupon();
const couponPanel = `
  <div class="neon-cart-coupon" style="padding:12px 0;border-top:1px solid #333;">
    ${coupon ? `
      <div style="display:flex;justify-content:space-between;align-items:center;">
        <div>
          <div style="font-size:13px;color:#8eff8e;">✅ ${coupon.code}</div>
          <div style="font-size:11px;color:#aaa;">${coupon.description || ''} — 折 NT$${coupon.discount_amount.toLocaleString()}</div>
        </div>
        <button type="button" onclick="window.__removeCoupon()" style="background:none;border:1px solid #666;color:#aaa;padding:4px 10px;border-radius:4px;cursor:pointer;">移除</button>
      </div>
    ` : `
      <div style="display:flex;gap:8px;">
        <input type="text" id="neon-coupon-input" placeholder="輸入優惠碼" style="flex:1;padding:8px;background:#1a1a1a;border:1px solid #444;color:#fff;border-radius:4px;text-transform:uppercase;" />
        <button type="button" onclick="window.__applyCoupon()" style="padding:8px 14px;background:#7c3aed;color:#fff;border:0;border-radius:4px;cursor:pointer;">套用</button>
      </div>
      <div id="neon-coupon-msg" style="font-size:11px;color:#f88;margin-top:6px;min-height:14px;"></div>
    `}
  </div>
`;
```

把 `couponPanel` 字串拼進你現有的 cart HTML(subtotal 區塊上方)。

### 3d. 綁定 apply / remove 全域函式

在 cart.js 檔案尾端(IIFE 外)或 CartState 定義後加:

```javascript
window.__applyCoupon = async function () {
  const inp = document.getElementById('neon-coupon-input');
  const msg = document.getElementById('neon-coupon-msg');
  const code = (inp?.value || '').trim();
  if (!code) { if (msg) msg.textContent = '請輸入優惠碼'; return; }
  const subtotal = CartState._cart.reduce((s, it) => s + it.unit_price * it.quantity, 0);
  const sb = (window.AuthSystem?._getClient?.()) || window.supabase.createClient(SUPABASE_URL, SUPABASE_ANON);
  if (msg) msg.textContent = '驗證中...';
  const r = await window.CouponEngine.validate(sb, code, subtotal);
  if (r.ok) {
    CartState.setCoupon(r);
    renderCartContent(); // 或你 cart drawer 的重繪函式
  } else {
    if (msg) { msg.style.color = '#f88'; msg.textContent = r.reasonText; }
  }
};

window.__removeCoupon = function () {
  CartState.clearCoupon();
  renderCartContent();
};
```

(把 `SUPABASE_URL` / `SUPABASE_ANON` 替換成你現有的常數。或者直接複用你 line 2137 那段 createClient。)

### 3e. checkout 時寫入 orders + 遞增 times_used

找到 line ~2186 的 `orders` insert。新增兩個欄位:

```javascript
const _shCoupon = CartState.getCoupon();
// ... 現有欄位
subtotal: subtotal,
coupon_code:            _shCoupon?.code || null,              // ← 新
coupon_discount_amount: _shCoupon?.discount_amount || 0,      // ← 新
shipping_fee: currentShippingFee,
```

在 orderError 檢查 **之後**、下一行 `const { error: itemsError }` **之前**,加:

```javascript
// 遞增 coupon 使用次數(fire-and-forget,失敗不阻擋結帳)
if (_shCoupon?.code) {
  window.CouponEngine.recordUsage(supabase, _shCoupon.code);
}
```

### 3f. CVS 結帳頁(`RowSH` 那組)同步

cart.js line ~1758 另一組結帳渲染,比照 3c + 3d 做法貼同樣的 coupon panel。

---

## Step 4:admin.html 新增「優惠碼」管理頁

### 4a. 在側邊 nav 新增一個 item

找到 `<div class="nav-item" data-page="products">` 附近,加一條:

```html
<div class="nav-item" data-page="coupons">
  <span>🎟️</span>
  <span>優惠碼</span>
</div>
```

### 4b. 在 pageTitles 字典新增

找到 `'products': '商品管理',` 附近,加:

```javascript
'coupons': '專屬優惠碼',
```

### 4c. 在 router switch 新增

找到 `else if (page === 'products') loadProducts();`,加:

```javascript
else if (page === 'coupons') loadCoupons();
```

### 4d. 新增 page section(放在 products page `</div>` 之後)

```html
<div id="coupons" class="page">
  <div class="page-header">
    <div>
      <h2 class="page-title">專屬優惠碼</h2>
      <p class="page-subtitle">僅自己能編輯,前台購物車可用</p>
    </div>
    <button class="btn-primary" onclick="openCouponModal()">+ 新增優惠碼</button>
  </div>

  <div class="card">
    <div style="padding:16px;">
      <table id="couponsTable" style="width:100%;">
        <thead>
          <tr style="text-align:left;border-bottom:1px solid #333;">
            <th style="padding:8px;">碼</th>
            <th>類型</th>
            <th>值</th>
            <th>最低消費</th>
            <th>有效期</th>
            <th>狀態</th>
            <th>已用</th>
            <th>操作</th>
          </tr>
        </thead>
        <tbody id="couponsTableBody"></tbody>
      </table>
    </div>
  </div>
</div>

<!-- Coupon Modal -->
<div id="couponModal" class="modal" style="display:none;">
  <div class="modal-content" style="max-width:520px;">
    <h3 id="couponModalTitle">新增優惠碼</h3>
    <div class="form-group">
      <label>優惠碼(英數,自動轉大寫)</label>
      <input type="text" id="couponCode" style="text-transform:uppercase;" placeholder="BLACKFRI200" />
    </div>
    <div class="form-group">
      <label>備註(給自己看,不給客人)</label>
      <input type="text" id="couponDesc" placeholder="黑五檔期,現折 NT$200" />
    </div>
    <div class="form-group">
      <label>折扣類型</label>
      <select id="couponType">
        <option value="fixed">固定金額(NT$)</option>
        <option value="percent">百分比(0.85 = 85 折)</option>
      </select>
    </div>
    <div class="form-group">
      <label id="couponValueLabel">折抵金額 NT$</label>
      <input type="number" id="couponValue" step="any" placeholder="200" />
    </div>
    <div class="form-group">
      <label>最低消費(NT$,0 = 無限制)</label>
      <input type="number" id="couponMinAmount" value="0" />
    </div>
    <div class="form-group" style="display:flex;gap:12px;">
      <div style="flex:1;">
        <label>有效起(空白 = 立即)</label>
        <input type="datetime-local" id="couponValidFrom" />
      </div>
      <div style="flex:1;">
        <label>有效迄(空白 = 永久)</label>
        <input type="datetime-local" id="couponValidUntil" />
      </div>
    </div>
    <div class="form-group">
      <label style="display:flex;align-items:center;gap:8px;">
        <input type="checkbox" id="couponActive" checked /> 啟用中
      </label>
    </div>
    <div style="display:flex;justify-content:flex-end;gap:8px;margin-top:16px;">
      <button class="btn-secondary" onclick="closeCouponModal()">取消</button>
      <button class="btn-primary" onclick="saveCoupon()">儲存</button>
    </div>
  </div>
</div>
```

### 4e. 新增 JS 函式(放在其他 loadXxx 函式附近)

```javascript
let editingCouponCode = null;

async function loadCoupons() {
  const { data, error } = await sb.from('coupons').select('*').order('created_at', { ascending: false });
  if (error) { showToast('載入優惠碼失敗:' + error.message, 'error'); return; }
  const tbody = document.getElementById('couponsTableBody');
  tbody.innerHTML = (data || []).map(c => {
    const valueDisplay = c.discount_type === 'fixed'
      ? `NT$${Number(c.discount_value).toLocaleString()}`
      : `${Math.round((1 - Number(c.discount_value)) * 100)}% off (${c.discount_value})`;
    const validRange = `${c.valid_from ? new Date(c.valid_from).toLocaleDateString() : '─'} ~ ${c.valid_until ? new Date(c.valid_until).toLocaleDateString() : '永久'}`;
    return `
      <tr style="border-bottom:1px solid #222;">
        <td style="padding:8px;font-family:monospace;">${c.code}</td>
        <td>${c.discount_type === 'fixed' ? '固定' : '百分比'}</td>
        <td>${valueDisplay}</td>
        <td>${Number(c.min_order_amount) ? 'NT$' + c.min_order_amount.toLocaleString() : '─'}</td>
        <td style="font-size:12px;">${validRange}</td>
        <td>${c.is_active ? '<span style="color:#8eff8e;">啟用</span>' : '<span style="color:#888;">停用</span>'}</td>
        <td>${c.times_used}</td>
        <td>
          <button onclick="editCoupon('${c.code}')" style="background:none;border:0;color:#7c3aed;cursor:pointer;">編輯</button>
          <button onclick="deleteCoupon('${c.code}')" style="background:none;border:0;color:#f88;cursor:pointer;">刪除</button>
        </td>
      </tr>
    `;
  }).join('');
}

function openCouponModal() {
  editingCouponCode = null;
  document.getElementById('couponModalTitle').textContent = '新增優惠碼';
  document.getElementById('couponCode').value = '';
  document.getElementById('couponCode').disabled = false;
  document.getElementById('couponDesc').value = '';
  document.getElementById('couponType').value = 'fixed';
  document.getElementById('couponValue').value = '';
  document.getElementById('couponMinAmount').value = 0;
  document.getElementById('couponValidFrom').value = '';
  document.getElementById('couponValidUntil').value = '';
  document.getElementById('couponActive').checked = true;
  document.getElementById('couponModal').style.display = 'flex';
}

function closeCouponModal() {
  document.getElementById('couponModal').style.display = 'none';
}

async function editCoupon(code) {
  const { data, error } = await sb.from('coupons').select('*').eq('code', code).single();
  if (error) { showToast('載入失敗:' + error.message, 'error'); return; }
  editingCouponCode = code;
  document.getElementById('couponModalTitle').textContent = '編輯優惠碼 ' + code;
  document.getElementById('couponCode').value = data.code;
  document.getElementById('couponCode').disabled = true;  // code 是 PK,不可改
  document.getElementById('couponDesc').value = data.description || '';
  document.getElementById('couponType').value = data.discount_type;
  document.getElementById('couponValue').value = data.discount_value;
  document.getElementById('couponMinAmount').value = data.min_order_amount || 0;
  document.getElementById('couponValidFrom').value = data.valid_from ? data.valid_from.slice(0, 16) : '';
  document.getElementById('couponValidUntil').value = data.valid_until ? data.valid_until.slice(0, 16) : '';
  document.getElementById('couponActive').checked = !!data.is_active;
  document.getElementById('couponModal').style.display = 'flex';
}

async function saveCoupon() {
  const code = document.getElementById('couponCode').value.trim().toUpperCase();
  if (!code) { showToast('請輸入優惠碼', 'error'); return; }
  const payload = {
    code,
    description: document.getElementById('couponDesc').value.trim() || null,
    discount_type: document.getElementById('couponType').value,
    discount_value: Number(document.getElementById('couponValue').value),
    min_order_amount: Number(document.getElementById('couponMinAmount').value) || 0,
    valid_from: document.getElementById('couponValidFrom').value || null,
    valid_until: document.getElementById('couponValidUntil').value || null,
    is_active: document.getElementById('couponActive').checked,
  };
  if (payload.discount_type === 'percent' && (payload.discount_value <= 0 || payload.discount_value >= 1)) {
    showToast('百分比需介於 0 ~ 1(例如 0.85 = 85 折)', 'error'); return;
  }
  let error;
  if (editingCouponCode) {
    ({ error } = await sb.from('coupons').update(payload).eq('code', editingCouponCode));
  } else {
    ({ error } = await sb.from('coupons').insert([payload]));
  }
  if (error) { showToast('儲存失敗:' + error.message, 'error'); return; }
  showToast('已儲存', 'success');
  closeCouponModal();
  loadCoupons();
}

async function deleteCoupon(code) {
  if (!confirm(`確定刪除優惠碼 ${code}?歷史訂單的 coupon_code 會變 null,但 coupon_discount_amount 仍保留。`)) return;
  const { error } = await sb.from('coupons').delete().eq('code', code);
  if (error) { showToast('刪除失敗:' + error.message, 'error'); return; }
  showToast('已刪除', 'success');
  loadCoupons();
}

// Type 切換時改 label
document.addEventListener('DOMContentLoaded', () => {
  const typeSel = document.getElementById('couponType');
  const label = document.getElementById('couponValueLabel');
  if (typeSel && label) {
    typeSel.addEventListener('change', () => {
      label.textContent = typeSel.value === 'fixed' ? '折抵金額 NT$' : '折扣率(0.85 = 85 折)';
    });
  }
});
```

---

## Step 5:匯出 CSV 多兩欄

### 5a. `exportOrdersCSV()`(admin.html ~line 4264)

找到 CSV header 字串,在最後加兩欄:

```javascript
// 原本的 header,例如:
// const header = ['訂單編號', '下單時間', ...其他欄位, '品項', '數量'];
// 改成:
const header = [...原欄位, '使用優惠碼', '優惠碼扣額'];
```

在 row 組裝邏輯,每一列也要加兩欄:

```javascript
// ...原本的 row
row.push(order.coupon_code || '');
row.push(Number(order.coupon_discount_amount) || 0);
```

### 5b. `exportOrderCashflowCSV()`(admin.html ~line 4388)

同樣處理 — 找到 header 陣列,append `'使用優惠碼', '優惠碼扣額'`。然後在 row 組裝處 append 兩個欄位值。

> ⚠️ 如果你的 xlsx「成本利潤表」有公式引用固定欄位(A-P),加欄位後公式會錯位。建議:
> 1. 加在最後面(Q、R 欄),舊公式都不受影響
> 2. 或者另開一個 sheet 「優惠碼明細」,xlsx 匯出時多塞一張

---

## 驗證 checklist

跑完 migration 後依序測:

- [ ] Supabase SQL Editor 跑 `select * from validate_coupon('TESTFIXED200', 2000);` 回 ok=t
- [ ] 以 anon key 直接 `select * from coupons;`:應該 **回空陣列**(RLS 擋住)
- [ ] 以 anon key `rpc('validate_coupon', { ... })`:應該能拿到結果(security definer 繞過)
- [ ] 前台購物車輸入 `TESTFIXED200`,subtotal ≥ 1500 → 套用成功,所有會員折扣消失
- [ ] 建一筆測試單,檢查 orders 表 `coupon_code` + `coupon_discount_amount` 有寫入
- [ ] Coupon times_used +1
- [ ] admin 以 **非** `nhkbee184@gmail.com` 登入,`loadCoupons()` 回空(SELECT policy 擋住);嘗試 insert 回 RLS violation
- [ ] 匯出當月 CSV,最後兩欄能看到使用狀況
- [ ] 刪掉測試碼 `delete from coupons where code like 'TEST%';`

---

## 附註

- **為什麼不用 edge function?** validate_coupon 是純 DB 邏輯,RPC + security definer 就夠了,不需要再架一層 Vercel function
- **為什麼 orders 不加外鍵 cascade?** 歷史訂單的 coupon_code 即使 coupon 被刪也不該連帶刪,只設 `on delete set null`
- **會員防刷怎麼辦?** 目前沒做「每會員限用 N 次」。若之後要加,新增 `coupon_usages(coupon_code, member_id, order_id, used_at)` 表,validate_coupon 多加一個 member_id 參數檢查
- **跟 brand_promo 互斥?** 跟所有會員機制都互斥(含 brand_promo),所以 cart 顯示 coupon 時要把 brand_promo 的 badge 也隱藏
