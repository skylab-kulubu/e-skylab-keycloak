import type { KcContext } from "./KcContext";
import type { I18n } from "./i18n";
import LegacyFrame from "./LegacyFrame";
import { getLegacyChromeProps, useLegacyChrome } from "./legacyChrome";
import { toClubPrimaryError, type ClubPrimaryError } from "./clubPrimaryErrors";

type ClubPrimaryProps = {
  kcContext: Extract<KcContext, { pageId: "sky-club-primary.ftl" }>;
  i18n: I18n;
};

const errorKey = {
  invalid_address: "clubPrimaryError.invalid_address",
  own_address: "clubPrimaryError.own_address",
  email_school_domain: "clubPrimaryError.email_school_domain",
  email_club_domain: "clubPrimaryError.email_club_domain",
  email_taken: "clubPrimaryError.email_taken",
  rate_limited: "clubPrimaryError.rate_limited",
  email_not_sent: "clubPrimaryError.email_not_sent",
  malformed_code: "clubPrimaryError.malformed_code",
  wrong_code: "clubPrimaryError.wrong_code",
  code_expired: "clubPrimaryError.code_expired",
  too_many_tries: "clubPrimaryError.too_many_tries",
  choice_unavailable: "clubPrimaryError.choice_unavailable"
} as const satisfies Record<ClubPrimaryError, string>;

/**
 * "Birincil e-postanı değiştir" (the SPI's sky-club-primary required action): a person whose Primary
 * e-mail is on the club's domain picks another one before anything else. The choose stage offers the
 * School and the proven Personal e-mail the SPI hands over (each only when Account center would apply
 * it) and a field for a new Personal e-mail ("Kod gönder"); the code stage takes the code mailed to it.
 * There is no skip, and the club address is never on the page. The way out is "Farklı bir hesapla giriş
 * yap" (Keycloak's restart of the flow, as Microsoft's "Use a different account"): it ends this sign-in
 * and its session and goes back to the first screen; the step comes back at this account's next sign-in.
 * The SPI decides the stage, the choices and the error; the page only words them.
 *
 * The choices are a form of their own: Enter in a field submits the field's form with its first submit
 * button, so the address field's form holds only "Kod gönder" (and the code field's "Doğrula"), and
 * Enter never chooses an address the person did not pick.
 */
export default function ClubPrimary(props: ClubPrimaryProps) {
  const { kcContext, i18n } = props;
  const { msgStr } = i18n;
  const title = msgStr("clubPrimaryTitle");
  const stage = kcContext.skyClubPrimaryStage === "code" ? "code" : "choose";
  const error = toClubPrimaryError(kcContext.skyClubPrimaryError);
  const address = kcContext.skyClubPrimaryAddress ?? "";
  const minutes = kcContext.skyClubPrimaryCodeMinutes ?? "10";
  const school = stage === "choose" ? kcContext.skyClubPrimarySchool : undefined;
  const personal = stage === "choose" ? kcContext.skyClubPrimaryPersonal : undefined;
  const hasChoices = Boolean(school || personal);
  const fieldId = stage === "code" ? "sky-club-primary-code" : "sky-club-primary-address";
  const describedBy = error === undefined ? undefined : "sky-club-primary-error";

  useLegacyChrome(i18n, title);

  return (
    <LegacyFrame
      {...getLegacyChromeProps(i18n)}
      mainId="sl-club-primary-main"
      titleId="sl-club-primary-title"
      title={title}
      description={msgStr("clubPrimaryDescription")}
    >
      {hasChoices && (
        <>
          <form
            id="kc-club-primary-choices-form"
            className="sl-club-primary__choices"
            action={kcContext.url.loginAction}
            method="post"
          >
            {school && (
              <button className="sl-legacy-submit" type="submit" name="sky-club-primary-action" value="school">
                {msgStr("clubPrimaryUseSchool", school)}
              </button>
            )}
            {personal && (
              <button className="sl-legacy-submit" type="submit" name="sky-club-primary-action" value="personal">
                {msgStr("clubPrimaryUsePersonal", personal)}
              </button>
            )}
          </form>
          <p id="sky-club-primary-or-new" className="sl-personal-email-offer__note sl-club-primary__or">
            {msgStr("clubPrimaryOrNew")}
          </p>
        </>
      )}
      <form
        id="kc-club-primary-form"
        className="sl-personal-email-offer sl-club-primary"
        action={kcContext.url.loginAction}
        method="post"
      >
        {stage === "code" && (
          <p id="sky-club-primary-code-sent" className="sl-personal-email-offer__sent">
            {msgStr("clubPrimaryCodeSent", address, minutes)}
          </p>
        )}
        <div className={error === undefined ? "sl-legacy-field" : "sl-legacy-field sl-legacy-field--error"}>
          <label htmlFor={fieldId}>
            {msgStr(stage === "code" ? "clubPrimaryCodeLabel" : "clubPrimaryAddressLabel")}
          </label>
          {stage === "code" ? (
            <input
              key="code"
              id="sky-club-primary-code"
              className="sl-legacy-input"
              name="code"
              type="text"
              inputMode="numeric"
              autoComplete="one-time-code"
              maxLength={12}
              autoFocus
              aria-invalid={error !== undefined}
              aria-describedby={describedBy}
            />
          ) : (
            <input
              key="address"
              id="sky-club-primary-address"
              className="sl-legacy-input"
              name="address"
              type="email"
              autoComplete="email"
              maxLength={255}
              defaultValue={address}
              autoFocus={!hasChoices}
              aria-invalid={error !== undefined}
              aria-describedby={describedBy}
            />
          )}
        </div>
        {error !== undefined && (
          <p
            id="sky-club-primary-error"
            className="sl-legacy-field-error sl-legacy-field-error--after-field"
            role="alert"
            data-sky-club-primary-error={error}
          >
            {msgStr(errorKey[error], kcContext.skyClubPrimaryAttemptsLeft ?? "")}
          </p>
        )}
        <div className="sl-personal-email-offer__actions">
          {stage === "code" ? (
            <>
              <button className="sl-legacy-submit" type="submit" name="sky-club-primary-action" value="verify">
                {msgStr("clubPrimaryVerify")}
              </button>
              <button
                className="sl-legacy-choice sl-personal-email-offer__secondary"
                type="submit"
                name="sky-club-primary-action"
                value="change"
                formNoValidate
              >
                {msgStr("clubPrimaryChange")}
              </button>
            </>
          ) : (
            <button
              className={hasChoices ? "sl-legacy-choice sl-personal-email-offer__secondary" : "sl-legacy-submit"}
              type="submit"
              name="sky-club-primary-action"
              value="send"
            >
              {msgStr("clubPrimarySend")}
            </button>
          )}
        </div>
      </form>
      {kcContext.url.loginRestartFlowUrl && (
        <div className="sl-legacy-try-another-way">
          <a id="sky-club-primary-other-account" className="sl-text-button" href={kcContext.url.loginRestartFlowUrl}>
            {msgStr("restartLoginTooltip")}
          </a>
        </div>
      )}
    </LegacyFrame>
  );
}
