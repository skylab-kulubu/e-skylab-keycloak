<#-- "Birincil e-postanı değiştir" (required action sky-club-primary) for a login theme without its own
     page; the SKY LAB login theme draws it in its own design. The texts are this extension's messages
     (theme-resources/messages). There is no skip, and the club address is never on the page; the way out is
     another account (Keycloak's restart of the flow ends this sign-in). The
     choices are a form of their own, so Enter in the address field sends the code (the first submit
     button of the field's form) and never chooses an address. -->
<#import "template.ftl" as layout>
<@layout.registrationLayout displayMessage=false; section>
    <#if section = "header">
        ${msg("clubPrimaryTitle")}
    <#elseif section = "form">
        <p id="sky-club-primary-description">${msg("clubPrimaryDescription")}</p>
        <#if skyClubPrimaryError?? && skyClubPrimaryError?has_content>
            <div id="sky-club-primary-error" data-sky-club-primary-error="${skyClubPrimaryError}" class="${properties.kcAlertClass!} pf-m-danger" role="alert">
                <span class="${properties.kcAlertTitleClass!}">${msg("clubPrimaryError." + skyClubPrimaryError, (skyClubPrimaryAttemptsLeft!""))}</span>
            </div>
        </#if>
        <#if (skyClubPrimaryStage!"choose") != "code" && ((skyClubPrimarySchool!"")?has_content || (skyClubPrimaryPersonal!"")?has_content)>
            <form id="kc-club-primary-choices-form" action="${url.loginAction}" method="post">
                <div class="${properties.kcFormButtonsWrapperClass!}">
                    <#if (skyClubPrimarySchool!"")?has_content>
                        <button type="submit" name="sky-club-primary-action" value="school"
                                class="${properties.kcButtonClass!} ${properties.kcButtonPrimaryClass!} ${properties.kcButtonBlockClass!}">${msg("clubPrimaryUseSchool", skyClubPrimarySchool)}</button>
                    </#if>
                    <#if (skyClubPrimaryPersonal!"")?has_content>
                        <button type="submit" name="sky-club-primary-action" value="personal"
                                class="${properties.kcButtonClass!} ${properties.kcButtonPrimaryClass!} ${properties.kcButtonBlockClass!}">${msg("clubPrimaryUsePersonal", skyClubPrimaryPersonal)}</button>
                    </#if>
                </div>
            </form>
            <p id="sky-club-primary-or-new" class="${properties.kcFormHelperTextClass!}">${msg("clubPrimaryOrNew")}</p>
        </#if>
        <form id="kc-club-primary-form" action="${url.loginAction}" method="post">
            <#if (skyClubPrimaryStage!"choose") == "code">
                <p id="sky-club-primary-code-sent">${msg("clubPrimaryCodeSent", (skyClubPrimaryAddress!""), (skyClubPrimaryCodeMinutes!"10"))}</p>
                <div class="${properties.kcFormGroupClass!}">
                    <label for="sky-club-primary-code" class="${properties.kcLabelClass!}">${msg("clubPrimaryCodeLabel")}</label>
                    <input id="sky-club-primary-code" name="code" type="text" inputmode="numeric" autocomplete="one-time-code"
                           maxlength="12" class="${properties.kcInputClass!}" autofocus/>
                </div>
                <div class="${properties.kcFormButtonsWrapperClass!}">
                    <button type="submit" name="sky-club-primary-action" value="verify"
                            class="${properties.kcButtonClass!} ${properties.kcButtonPrimaryClass!} ${properties.kcButtonBlockClass!}">${msg("clubPrimaryVerify")}</button>
                    <button type="submit" name="sky-club-primary-action" value="change" formnovalidate
                            class="${properties.kcButtonClass!} ${properties.kcButtonDefaultClass!} ${properties.kcButtonBlockClass!}">${msg("clubPrimaryChange")}</button>
                </div>
            <#else>
                <div class="${properties.kcFormGroupClass!}">
                    <label for="sky-club-primary-address" class="${properties.kcLabelClass!}">${msg("clubPrimaryAddressLabel")}</label>
                    <input id="sky-club-primary-address" name="address" type="email" autocomplete="email" maxlength="255"
                           value="${skyClubPrimaryAddress!""}" class="${properties.kcInputClass!}"/>
                </div>
                <div class="${properties.kcFormButtonsWrapperClass!}">
                    <button type="submit" name="sky-club-primary-action" value="send"
                            class="${properties.kcButtonClass!} ${properties.kcButtonDefaultClass!} ${properties.kcButtonBlockClass!}">${msg("clubPrimarySend")}</button>
                </div>
            </#if>
        </form>
        <#if url.loginRestartFlowUrl??>
            <div id="sky-club-primary-other-account-wrapper" class="${properties.kcFormOptionsWrapperClass!}">
                <a id="sky-club-primary-other-account" href="${url.loginRestartFlowUrl}">${msg("clubPrimaryOtherAccount")}</a>
            </div>
        </#if>
    </#if>
</@layout.registrationLayout>
