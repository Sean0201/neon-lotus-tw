/**
 * coupon-engine.js — NEON LOTUS TW
 * ─────────────────────────────────────────────────────────────────
 * 專屬優惠碼引擎 — 跟會員折扣(等級/生日/滿額/折抵金/品牌活動)互斥
 *
 * 設計:
 *   - 購物車套用 coupon → 全部 regular items 以「原價」計算,coupon 折抵完直接是 total
 *   - 不呼叫 discount-engine 的 tier/birthday/bulk/credit 任何一層
 *   - 跟特價品(is_promo)邏輯類似:promo 原價 + regular 原價 都進 subtotal,coupon 折抵再扣
 *
 * 驗證來源:
 *   後端 Supabase RPC `validate_coupon(code, amount)` — 不直接讀 coupons 表
 *   (前端完全看不到 coupons 表內容,避免被撈完整碼清單)
 *
 * 用法:
 *   const r = await CouponEngine.validate(supabaseClient, 'BLACKFRI200', subtotal);
 *   if (r.ok) { applyCoupon(r); } else { showError(r.reasonText); }
 *
 *   const breakdown = CouponEngine.compute({ subtotal, coupon: { discount_amount: 200 } });
 *   // → { subtotal, coupon_discount: 200, total: subtotal - 200 }
 * ─────────────────────────────────────────────────────────────────
 */
'use strict';

(function () {
  const REASON_TEXT = {
    ok: '優惠碼已套用',
    not_found: '優惠碼不存在,請確認後重新輸入',
    inactive: '此優惠碼已停用',
    not_started: '此優惠碼尚未開始',
    expired: '此優惠碼已過期',
    min_amount: '未達最低消費門檻',
  };

  /**
   * 呼叫 Supabase validate_coupon RPC
   * @param {object} sb - Supabase client
   * @param {string} code - 使用者輸入的碼(會自動 upper + trim)
   * @param {number} subtotal - regular + promo items 原價小計
   * @returns {Promise<{ok, reason, reasonText, code, discount_amount, discount_type, description}>}
   */
  async function validate(sb, code, subtotal) {
    const cleanCode = String(code || '').trim().toUpperCase();
    if (!cleanCode) {
      return { ok: false, reason: 'not_found', reasonText: REASON_TEXT.not_found, code: '', discount_amount: 0 };
    }
    try {
      const { data, error } = await sb.rpc('validate_coupon', {
        p_code: cleanCode,
        p_order_amount: subtotal,
      });
      if (error) {
        console.error('[coupon-engine] RPC error:', error);
        return { ok: false, reason: 'rpc_error', reasonText: `驗證失敗:${error.message}`, code: cleanCode, discount_amount: 0 };
      }
      const row = Array.isArray(data) ? data[0] : data;
      if (!row) {
        return { ok: false, reason: 'not_found', reasonText: REASON_TEXT.not_found, code: cleanCode, discount_amount: 0 };
      }
      let reasonText = REASON_TEXT[row.reason] || '優惠碼驗證失敗';
      if (row.reason === 'min_amount') {
        // discount_amount 欄位這時候裝的是 min_order_amount (RPC 的設計)
        reasonText = `未達最低消費門檻 NT$${Number(row.discount_amount).toLocaleString()}`;
      }
      return {
        ok: !!row.ok,
        reason: row.reason,
        reasonText,
        code: cleanCode,
        discount_type: row.discount_type || null,
        discount_amount: row.ok ? Number(row.discount_amount) || 0 : 0,
        description: row.description || '',
      };
    } catch (err) {
      console.error('[coupon-engine] validate() exception:', err);
      return { ok: false, reason: 'exception', reasonText: `系統錯誤:${err.message}`, code: cleanCode, discount_amount: 0 };
    }
  }

  /**
   * 計算 coupon 套用後的金額(純 function,不打 API)
   * @param {object} opts
   * @param {number} opts.subtotal - regular + promo items 原價小計
   * @param {object} opts.coupon   - { code, discount_amount, description }
   * @returns {{ subtotal, coupon_discount, after_coupon }}
   */
  function compute({ subtotal, coupon }) {
    const sub = Number(subtotal) || 0;
    if (!coupon || !coupon.discount_amount) {
      return { subtotal: sub, coupon_discount: 0, after_coupon: sub };
    }
    const discount = Math.max(0, Math.min(Number(coupon.discount_amount) || 0, sub));
    return {
      subtotal: sub,
      coupon_discount: discount,
      after_coupon: sub - discount,
    };
  }

  /**
   * 建單成功後呼叫 — 遞增 coupons.times_used (atomic in DB)
   * @param {object} sb - Supabase client
   * @param {string} code
   */
  async function recordUsage(sb, code) {
    const cleanCode = String(code || '').trim().toUpperCase();
    if (!cleanCode) return;
    try {
      const { error } = await sb.rpc('increment_coupon_usage', { p_code: cleanCode });
      if (error) console.warn('[coupon-engine] recordUsage failed:', error.message);
    } catch (err) {
      console.warn('[coupon-engine] recordUsage exception:', err);
    }
  }

  /* ─── Export ─── */
  const api = { validate, compute, recordUsage, REASON_TEXT };

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = api;
  } else if (typeof window !== 'undefined') {
    window.CouponEngine = api;
  }
})();
