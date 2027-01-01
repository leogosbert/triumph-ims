"use server";

import { revalidatePath } from "next/cache";
import { redirect } from "next/navigation";
import { requireManager } from "@/lib/context";
import { toNumber } from "@/lib/fields";
import { optional, str } from "@/lib/format";
import { friendlyError, withNotice } from "@/lib/messages";
import { isRole, type Role } from "@/lib/roles";

const HEX = /^#[0-9A-Fa-f]{6}$/;
const CCY = /^[A-Z]{3}$/;

export async function updateCompany(form: FormData) {
  const { supabase, company } = await requireManager();
  const back = "/settings/company";

  const name = str(form, "name");
  const base = str(form, "base_currency").toUpperCase();
  const second = (optional(form, "second_currency") ?? "").toUpperCase() || null;
  const primary = str(form, "primary_color");
  const accent = str(form, "accent_color");

  if (name.length < 2) redirect(withNotice(back, { error: "Please enter the company name." }));
  if (second && second === base) redirect(withNotice(back, { error: "The second currency must be different from the main one." }));
  if (!CCY.test(base) || (second && !CCY.test(second)))
    redirect(withNotice(back, { error: "Currencies must be 3-letter codes, like TZS or USD." }));
  if (!HEX.test(primary) || !HEX.test(accent)) redirect(withNotice(back, { error: "Please pick valid colours." }));

  const num = (k: string) => {
    const v = toNumber(str(form, k));
    return v === null || Number.isNaN(v) ? NaN : v;
  };
  const vat = num("vat_rate");
  const validity = num("quote_validity_days");
  const minMargin = num("quote_min_margin_pct");
  const approvalAbove = num("quote_approval_above");
  if (!(vat >= 0 && vat <= 100)) redirect(withNotice(back, { error: "VAT rate must be between 0 and 100." }));
  if (!(Number.isInteger(validity) && validity >= 1 && validity <= 365))
    redirect(withNotice(back, { error: "Validity must be a whole number of days (1–365)." }));
  if (!(minMargin >= 0 && minMargin <= 100)) redirect(withNotice(back, { error: "Minimum margin must be between 0 and 100." }));
  if (!(approvalAbove >= 0)) redirect(withNotice(back, { error: "Approval limit must be a number." }));
  const poAbove = num("po_approval_above");
  if (!(poAbove >= 0)) redirect(withNotice(back, { error: "PO approval limit must be a number." }));

  const invoiceFields: Record<string, unknown> = {};
  if (form.has("invoice_due_days")) {
    const days = num("invoice_due_days");
    if (!(Number.isInteger(days) && days >= 0 && days <= 365))
      redirect(withNotice(back, { error: "Payment days must be a whole number (0–365)." }));
    invoiceFields.invoice_due_days = days;
    invoiceFields.invoice_terms = optional(form, "invoice_terms");
  }
  // Goods and services (v1.21): withholding tax on services (only on screen once that SQL is run).
  if (form.has("wht_rate")) {
    const wht = num("wht_rate");
    if (!(wht >= 0 && wht <= 30)) redirect(withNotice(back, { error: "Withholding tax must be between 0 and 30." }));
    invoiceFields.wht_rate = wht;
  }
  // Stage 13: mobile-money pay numbers and reminder timing (only on screen once that SQL is run).
  if (form.has("mobile_money_details")) invoiceFields.mobile_money_details = optional(form, "mobile_money_details");
  const days = (k: string, lo: number, hi: number, label: string) => {
    if (!form.has(k)) return;
    const v = num(k);
    if (!(Number.isInteger(v) && v >= lo && v <= hi)) redirect(withNotice(back, { error: `${label} must be a whole number (${lo}–${hi}).` }));
    invoiceFields[k] = v;
  };
  days("quote_followup_days", 0, 60, "Quotation follow-up days");
  days("invoice_remind_before_days", 0, 30, "Reminder days before due");
  days("invoice_overdue_every_days", 1, 90, "Overdue reminder days");

  const { error } = await supabase
    .from("companies")
    .update({
      ...invoiceFields,
      vat_rate: vat,
      quote_validity_days: validity,
      quote_min_margin_pct: minMargin,
      quote_approval_above: approvalAbove,
      quote_terms: optional(form, "quote_terms"),
      po_approval_above: poAbove,
      po_terms: optional(form, "po_terms"),
      name,
      legal_name: optional(form, "legal_name"),
      tin: optional(form, "tin"),
      vrn: optional(form, "vrn"),
      registration_no: optional(form, "registration_no"),
      address: optional(form, "address"),
      phone: optional(form, "phone"),
      email: optional(form, "email")?.toLowerCase() ?? null,
      website: optional(form, "website"),
      base_currency: base,
      second_currency: second,
      primary_color: primary,
      accent_color: accent,
      bank_details: optional(form, "bank_details"),
      document_footer: optional(form, "document_footer"),
    })
    .eq("id", company.id);

  if (error) redirect(withNotice(back, { error: friendlyError(error.message) }));
  revalidatePath("/", "layout");
  redirect(withNotice(back, { msg: "Company details saved." }));
}

/** Saves the storage path of a logo the browser has just uploaded. */
export async function setLogo(path: string | null) {
  const { supabase, company } = await requireManager();
  if (path !== null && !path.startsWith(`${company.id}/`)) {
    return { error: "That file does not belong to this company." };
  }
  const old = company.logo_path;
  const { data: changed, error } = await supabase.from("companies").update({ logo_path: path }).eq("id", company.id).select("id");
  if (error || !changed?.length) return { error: friendlyError(error?.message ?? "0 rows") };
  if (old && old !== path) {
    await supabase.storage.from("branding").remove([old]);
  }
  revalidatePath("/", "layout");
  return { error: null };
}

/** Ticked extra roles (the main role is left out). */
function extraRoles(form: FormData, main: Role): Role[] {
  return [...new Set(form.getAll("extra").map(String))].filter((r): r is Role => isRole(r) && r !== main);
}

export async function inviteMember(form: FormData) {
  const { supabase, company } = await requireManager();
  const back = "/settings/team";
  const email = str(form, "email").toLowerCase();
  const role = str(form, "role");
  if (!isRole(role)) redirect(withNotice(back, { error: "Please choose a role." }));

  // With the multiple-roles SQL the invitation can carry extra roles too.
  const { error } =
    form.get("multi") === "1"
      ? await supabase.rpc("invite_member", { p_company: company.id, p_email: email, p_role: role, p_extra: extraRoles(form, role) })
      : await supabase.rpc("invite_member", { p_company: company.id, p_email: email, p_role: role });
  if (error) redirect(withNotice(back, { error: friendlyError(error.message) }));
  revalidatePath(back);
  redirect(
    withNotice(back, {
      msg: `Invitation saved. Ask ${email} to open the app and create an account with this email; they'll be offered to join.`,
    }),
  );
}

export async function revokeInvitation(form: FormData) {
  const { supabase } = await requireManager();
  const { error } = await supabase.rpc("revoke_invitation", { p_invitation: str(form, "invitation_id") });
  const back = "/settings/team";
  if (error) redirect(withNotice(back, { error: friendlyError(error.message) }));
  revalidatePath(back);
  redirect(withNotice(back, { msg: "Invitation cancelled." }));
}

export async function updateMember(form: FormData) {
  const { supabase } = await requireManager();
  const back = "/settings/team";
  const role = str(form, "role");
  const active = str(form, "active") === "true";
  if (!isRole(role)) redirect(withNotice(back, { error: "Please choose a role." }));

  const membership = str(form, "membership_id");
  // Main role and extra roles first (it keeps a manager in place), then access on or off.
  if (form.get("multi") === "1") {
    const { error } = await supabase.rpc("set_member_roles", { p_membership: membership, p_role: role, p_extra: extraRoles(form, role) });
    if (error) redirect(withNotice(back, { error: friendlyError(error.message) }));
  }
  const { error } = await supabase.rpc("update_membership", {
    p_membership: membership,
    p_role: role,
    p_active: active,
  });
  if (error) redirect(withNotice(back, { error: friendlyError(error.message) }));
  revalidatePath(back);
  redirect(withNotice(back, { msg: "Team member updated." }));
}
