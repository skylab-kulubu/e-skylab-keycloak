import { cleanup, render, waitFor } from "@testing-library/react";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { getClubPrimaryPreview, getDevKcContextForPage } from "../devKcContext";
import type { KcContext } from "./KcContext";
import KcPage from "./KcPage";
import { clubPrimaryErrors, toClubPrimaryError } from "./clubPrimaryErrors";

type ClubPrimaryContext = Extract<KcContext, { pageId: "sky-club-primary.ftl" }>;

async function renderClubPrimary(attributes: Record<string, string | undefined>, languageTag: "tr" | "en" = "tr") {
  const kcContext = {
    ...getDevKcContextForPage("sky-club-primary.ftl", languageTag),
    ...attributes
  } as ClubPrimaryContext;
  const view = render(<KcPage kcContext={kcContext} />);
  await waitFor(() => {
    expect(view.container.querySelector(".sl-legacy-shell")).toHaveAttribute("data-sl-translations", "ready");
    expect(view.container.querySelector("#kc-club-primary-form")).not.toBeNull();
  });
  return view;
}

describe("the club-domain Primary e-mail step (sky-club-primary.ftl)", () => {
  beforeAll(() => {
    window.history.replaceState(null, "", "/?viewMode=docs");
  });

  afterEach(() => {
    cleanup();
  });

  it("says why with the decided copy and offers the person's own addresses, without a skip", async () => {
    const { container } = await renderClubPrimary({});

    expect(container.querySelector("h1")).toHaveTextContent("Birincil e-postanı değiştir");
    expect(container.querySelector(".sl-legacy-intro p")).toHaveTextContent(
      "Birincil e-postan kulübün ortak kutusuna gidiyor. Devam etmek için başka bir adresi birincil yap."
    );
    const form = container.querySelector("form#kc-club-primary-form");
    expect(form).toHaveAttribute("method", "post");
    const school = container.querySelector('button[name="sky-club-primary-action"][value="school"]');
    expect(school).toHaveTextContent("Okul e-postanı kullan: ada.lovelace@std.yildiz.edu.tr");
    const personal = container.querySelector('button[name="sky-club-primary-action"][value="personal"]');
    expect(personal).toHaveTextContent("Kişisel e-postanı kullan: ada.lovelace@example.org");
    expect(container.querySelector("#sky-club-primary-or-new")).toHaveTextContent("Ya da yeni bir kişisel e-posta ekle.");
    const address = container.querySelector("input#sky-club-primary-address");
    expect(address).toHaveAttribute("name", "address");
    expect(address).toHaveAttribute("type", "email");
    expect(container.querySelector('label[for="sky-club-primary-address"]')).toHaveTextContent("Kişisel e-posta adresin");
    expect(container.querySelector('button[value="send"]')).toHaveTextContent("Kod gönder");

    expect(container.querySelector('button[value="skip"]')).toBeNull();
    expect(container.querySelector('button[name="cancel-aia"]')).toBeNull();
    expect(container.textContent).not.toContain("Şimdilik geç");
    expect(form?.textContent).not.toContain("yildizskylab.com");
    expect(container.querySelector("#kc-club-primary-choices-form")?.textContent).not.toContain("yildizskylab.com");
    expect(container.querySelector("#sky-club-primary-error")).toBeNull();
    expect(document.title).toBe("Birincil e-postanı değiştir · SKY LAB");
  });

  it("offers another account through Keycloak's restart of the flow, in both stages and never as a skip", async () => {
    for (const stage of ["choose", "code"] as const) {
      const { container } = await renderClubPrimary({ skyClubPrimaryStage: stage, skyClubPrimaryAddress: "ada@example.org" });
      const other = container.querySelector("a#sky-club-primary-other-account");
      expect(other).toHaveTextContent("Farklı bir hesapla giriş yap");
      expect(other).toHaveAttribute("href", getDevKcContextForPage("sky-club-primary.ftl").url.loginRestartFlowUrl);
      expect(other?.closest("form")).toBeNull();
      cleanup();
    }
    const { container } = await renderClubPrimary({}, "en");
    expect(container.querySelector("a#sky-club-primary-other-account")).toHaveTextContent("Sign in with a different account");
  });

  it("sends the code on Enter in the address field, never a choice", async () => {
    const { container } = await renderClubPrimary({});

    const address = container.querySelector<HTMLInputElement>("input#sky-club-primary-address");
    const form = address?.form;
    expect(form?.id).toBe("kc-club-primary-form");
    // Enter submits the field's form with its first submit button (HTML's implicit submission).
    const first = form?.querySelector('button[type="submit"], input[type="submit"]');
    expect(first).toHaveAttribute("name", "sky-club-primary-action");
    expect(first).toHaveAttribute("value", "send");
    expect(form?.querySelector('[value="school"], [value="personal"]')).toBeNull();

    const choices = container.querySelector("form#kc-club-primary-choices-form");
    expect(choices).toHaveAttribute("method", "post");
    expect(choices?.getAttribute("action")).toBe(form?.getAttribute("action"));
    expect(choices?.querySelector('button[value="school"]')).not.toBeNull();
    expect(choices?.querySelector('button[value="personal"]')).not.toBeNull();
    expect(choices?.querySelector("input")).toBeNull();
  });

  it("verifies the code on Enter in the code field", async () => {
    const { container } = await renderClubPrimary(getClubPrimaryPreview("code"));

    const form = container.querySelector<HTMLInputElement>("input#sky-club-primary-code")?.form;
    expect(form?.querySelector('button[type="submit"]')).toHaveAttribute("value", "verify");
  });

  it("offers only the address field when there is nothing to choose", async () => {
    const { container } = await renderClubPrimary(getClubPrimaryPreview("none"));

    expect(container.querySelector('button[value="school"]')).toBeNull();
    expect(container.querySelector('button[value="personal"]')).toBeNull();
    expect(container.querySelector("#sky-club-primary-or-new")).toBeNull();
    expect(container.querySelector("#kc-club-primary-choices-form")).toBeNull();
    expect(container.querySelector("input#sky-club-primary-address")).not.toBeNull();
    expect(container.querySelector('button[value="send"]')).toHaveClass("sl-legacy-submit");
  });

  it("shows the code stage with the address, the minutes and the tries left after a wrong code", async () => {
    const { container } = await renderClubPrimary(getClubPrimaryPreview("code"));

    expect(container.querySelector("#sky-club-primary-code-sent")).toHaveTextContent(
      "ada.yeni@example.org adresine 6 haneli bir kod gönderdik. Kod 10 dakika geçerli."
    );
    const code = container.querySelector("input#sky-club-primary-code");
    expect(code).toHaveAttribute("name", "code");
    expect(code).toHaveAttribute("autocomplete", "one-time-code");
    expect(code).toHaveAttribute("inputmode", "numeric");
    expect(code).toHaveAttribute("aria-invalid", "true");
    expect(code).toHaveAttribute("aria-describedby", "sky-club-primary-error");
    expect(container.querySelector("#sky-club-primary-error")).toHaveTextContent("Kod yanlış. 4 deneme hakkın kaldı.");
    expect(container.querySelector('button[value="verify"]')).toHaveTextContent("Doğrula ve devam et");
    expect(container.querySelector('button[value="change"]')).toHaveTextContent("Başka bir adres yaz");
    expect(container.querySelector('button[value="school"]')).toBeNull();
    expect(container.querySelector("input#sky-club-primary-address")).toBeNull();
  });

  it("ignores choices the SPI would never send on the code stage", async () => {
    const { container } = await renderClubPrimary({
      skyClubPrimaryStage: "code",
      skyClubPrimaryAddress: "ada.yeni@example.org",
      skyClubPrimarySchool: "ada.lovelace@std.yildiz.edu.tr"
    });
    expect(container.querySelector('button[value="school"]')).toBeNull();
  });

  it("words every error code", async () => {
    for (const error of clubPrimaryErrors) {
      const view = await renderClubPrimary({ skyClubPrimaryError: error, skyClubPrimaryAttemptsLeft: "2" });
      const sentence = view.container.querySelector("#sky-club-primary-error")?.textContent ?? "";
      expect(sentence.length, error).toBeGreaterThan(10);
      expect(sentence, error).not.toContain("clubPrimaryError");
      expect(view.container.querySelector("#sky-club-primary-error"), error).toHaveAttribute("data-sky-club-primary-error", error);
      view.unmount();
    }
    const taken = await renderClubPrimary(getClubPrimaryPreview("taken"));
    expect(taken.container.querySelector("#sky-club-primary-error")).toHaveTextContent("başka bir hesapta kayıtlı");
  });

  it("shows no error for a code it does not know", async () => {
    expect(toClubPrimaryError("something_else")).toBeUndefined();
    expect(toClubPrimaryError(undefined)).toBeUndefined();
    const { container } = await renderClubPrimary({ skyClubPrimaryError: "<b>x</b>" });
    expect(container.querySelector("#sky-club-primary-error")).toBeNull();
  });

  it("speaks English from i18n.ts", async () => {
    const { container } = await renderClubPrimary({}, "en");
    expect(container.querySelector("h1")).toHaveTextContent("Change your primary e-mail");
    expect(container.querySelector(".sl-legacy-intro p")).toHaveTextContent(
      "Your primary e-mail goes to the club's shared mailbox. To continue, make another address your primary."
    );
    expect(container.querySelector('button[value="school"]')).toHaveTextContent("Use your school e-mail:");
    expect(document.documentElement.lang).toBe("en");
  });
});
