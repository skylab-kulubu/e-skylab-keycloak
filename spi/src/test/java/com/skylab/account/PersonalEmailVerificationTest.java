package com.skylab.account;

import com.fasterxml.jackson.databind.JsonNode;
import org.junit.jupiter.api.Test;
import org.keycloak.models.KeycloakSession;
import org.keycloak.models.RealmModel;
import org.keycloak.models.UserModel;
import org.keycloak.models.UserProvider;
import org.keycloak.util.JsonSerialization;

import java.util.stream.Stream;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static org.mockito.ArgumentMatchers.anyInt;
import static org.mockito.ArgumentMatchers.anyMap;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

/** The rules Account center and the first-login offer share for a Personal e-mail. */
class PersonalEmailVerificationTest {

    @Test
    void universityAddressesAndEverySubdomainAreSchoolDomains() {
        for (String address : new String[] {
                "ada@std.yildiz.edu.tr", "ada@yildiz.edu.tr", "Ada@YILDIZ.EDU.TR", "ada@ce.yildiz.edu.tr",
                "ada@a.b.yildiz.edu.tr", "ada@std.yildiz.edu.tr.", "ada@Std.Yildiz.Edu.Tr..", "\"a@b\"@yildiz.edu.tr"}) {
            assertTrue(PersonalEmailVerification.isSchoolDomain(address), address);
        }
        for (String address : new String[] {
                "ada@notyildiz.edu.tr", "ada@yildiz.edu.tr.example.org", "ada@yildiz.edu", "ada@example.org",
                "ada@yildizedu.tr", "yildiz.edu.tr", "", null}) {
            assertFalse(PersonalEmailVerification.isSchoolDomain(address), String.valueOf(address));
        }
    }

    // Delta review L1: Keycloak's validator accepts these, and the SMTP sender's IDN.toASCII turns each
    // back into yildiz.edu.tr, so the code would reach the university mailbox.
    @Test
    void unicodeLookAlikesOfTheUniversityDomainAreSchoolDomainsToo() {
        for (String address : new String[] {
                "x@\uFF59ildiz.edu.tr",            // fullwidth y
                "x@yildiz\uFF0Eedu\uFF0Etr",        // fullwidth full stops
                "x@yildiz\u3002edu\u3002tr",        // ideographic full stops
                "x@yildiz\uFF61edu\uFF61tr",        // halfwidth ideographic full stops
                "x@yildiz.edu.tr\u200B",            // zero-width space
                "x@yil\u00ADdiz.edu.tr",            // soft hyphen
                "x@STD\uFF0E\uFF39ILDIZ.EDU.TR",     // subdomain, fullwidth capital Y
                "x+tag@yildiz.edu.tr"}) {
            assertTrue(PersonalEmailVerification.isSchoolDomain(address), address);
        }
        // Not the university's domain: other punycode domains and a quoted local part.
        for (String address : new String[] {
                "x@y\u0131ldiz.edu.tr", "x@y\u0130ldiz.edu.tr", "\"x@yildiz.edu.tr\"@gmail.com", "x@\u00F6rnek.com.tr"}) {
            assertFalse(PersonalEmailVerification.isSchoolDomain(address), address);
        }
        assertEquals("xn--rnek-4qa.com.tr", PersonalEmailVerification.asciiDomain("x@\u00F6rnek.com.tr"));
        assertEquals("yildiz.edu.tr", PersonalEmailVerification.asciiDomain("x@Yildiz\u3002EDU\u3002tr\u3002"));
    }

    @Test
    void aDomainWithoutAnAsciiFormIsNotAValidAddress() {
        String tooLongLabel = "x@" + "a".repeat(64) + ".com";
        assertEquals(null, PersonalEmailVerification.asciiDomain(tooLongLabel));
        assertEquals(null, PersonalEmailVerification.asciiDomain("x@"));
        assertEquals(null, PersonalEmailVerification.asciiDomain("no-at-sign"));
        assertFalse(PersonalEmailVerification.isSchoolDomain(tooLongLabel));
        KeycloakSession session = mock(KeycloakSession.class);
        org.keycloak.models.KeycloakContext context = mock(org.keycloak.models.KeycloakContext.class);
        RealmModel realm = mock(RealmModel.class);
        when(session.getContext()).thenReturn(context);
        when(context.getRealm()).thenReturn(realm);
        assertFalse(PersonalEmailVerification.isValidAddress(session, tooLongLabel));
        assertTrue(PersonalEmailVerification.isValidAddress(session, "ada@example.org"));
    }

    // Keycloak 26.8.3 refuses a domain that is not ASCII where the realm sends mail over SMTP without
    // "Allow UTF-8" (as ours does); a look-alike is still valid in its ASCII form, so it can keep the
    // answer of the domain it imitates. A wrong address stays wrong in both forms.
    @Test
    void aUnicodeLookAlikeIsRefusedButValidOnceItsDomainIsAscii() {
        KeycloakSession session = mock(KeycloakSession.class);
        org.keycloak.models.KeycloakContext context = mock(org.keycloak.models.KeycloakContext.class);
        RealmModel realm = mock(RealmModel.class);
        when(session.getContext()).thenReturn(context);
        when(context.getRealm()).thenReturn(realm);
        when(realm.getSmtpConfig()).thenReturn(java.util.Map.of("host", "smtp.example.org"));
        String lookAlike = "x@yildiz\u3002edu\u3002tr";
        assertFalse(PersonalEmailVerification.isValidAddress(session, lookAlike));
        assertTrue(PersonalEmailVerification.isValidOnceAscii(session, lookAlike));
        assertTrue(PersonalEmailVerification.isSchoolDomain(lookAlike));
        assertTrue(PersonalEmailVerification.isValidOnceAscii(session, "ada@example.org"));
        assertFalse(PersonalEmailVerification.isValidOnceAscii(session, "not an address@example.org"));
        assertFalse(PersonalEmailVerification.isValidOnceAscii(session, "\u00e7a@example.org"), "a local part that is not ASCII");
        assertFalse(PersonalEmailVerification.isValidOnceAscii(session, "no-at-sign"));
        assertFalse(PersonalEmailVerification.isValidOnceAscii(session, null));
    }

    @Test
    void anAddressThatIsAnotherPersonsUsernameIsTaken() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        UserProvider users = mock(UserProvider.class);
        when(session.users()).thenReturn(users);
        when(users.searchForUserStream(eq(realm), anyMap(), anyInt(), anyInt())).thenAnswer(call -> Stream.empty());
        UserModel person = mock(UserModel.class);
        when(person.getId()).thenReturn("person");
        UserModel other = mock(UserModel.class);
        when(other.getId()).thenReturn("other");

        when(users.getUserByUsername(realm, "old.address@example.org")).thenReturn(other);
        assertTrue(PersonalEmailVerification.isTakenByAnother(session, realm, person, "old.address@example.org"));

        when(users.getUserByUsername(realm, "own.username@example.org")).thenReturn(person);
        assertFalse(PersonalEmailVerification.isTakenByAnother(session, realm, person, "own.username@example.org"),
                "the person's own username is not someone else's");
        assertFalse(PersonalEmailVerification.isTakenByAnother(session, realm, person, "free@example.org"));
    }

    // Ortak-kutu 29: another person's Club e-mail is taken like their School or Personal e-mail.
    @Test
    void anAddressThatIsAnotherPersonsClubEmailIsTaken() {
        KeycloakSession session = mock(KeycloakSession.class);
        RealmModel realm = mock(RealmModel.class);
        UserProvider users = mock(UserProvider.class);
        when(session.users()).thenReturn(users);
        UserModel person = mock(UserModel.class);
        when(person.getId()).thenReturn("person");
        UserModel holder = mock(UserModel.class);
        when(holder.getId()).thenReturn("holder");
        when(users.searchForUserStream(eq(realm), anyMap(), anyInt(), anyInt())).thenAnswer(call -> {
            java.util.Map<String, String> params = call.getArgument(1);
            return "ada@yildizskylab.com".equals(params.get(ClubEmail.ATTRIBUTE)) ? Stream.of(holder) : Stream.empty();
        });

        assertTrue(PersonalEmailVerification.isTakenByAnother(session, realm, person, "ada@yildizskylab.com"));
        assertTrue(PersonalEmailVerification.isTakenByAnother(session, realm, null, "ada@yildizskylab.com"),
                "an account about to be opened may not take it either");
        assertFalse(PersonalEmailVerification.isTakenByAnother(session, realm, holder, "ada@yildizskylab.com"),
                "the holder's own Club e-mail is not someone else's");
    }

    @Test
    void accountCenterAnswersAClubAddressWith400OnTheAddressField() throws Exception {
        JsonNode body = JsonSerialization.mapper.readTree(Problems.emailClubDomain().body());
        assertEquals(400, body.get("status").intValue());
        assertEquals("email_club_domain", body.get("code").textValue());
        assertEquals("address", body.get("field").textValue());
        assertEquals("Kulüp adresleri kişisel e-posta olamaz.", body.get("detail").textValue());
        body = JsonSerialization.mapper.readTree(Problems.primaryClubDomain().body());
        assertEquals(400, body.get("status").intValue());
        assertEquals("email_club_domain", body.get("code").textValue());
        assertEquals("which", body.get("field").textValue());
    }

    @Test
    void accountCenterAnswersAUniversityAddressWith400OnTheAddressField() throws Exception {
        JsonNode body = JsonSerialization.mapper.readTree(Problems.emailSchoolDomain().body());
        assertEquals(400, body.get("status").intValue());
        assertEquals("email_school_domain", body.get("code").textValue());
        assertEquals("address", body.get("field").textValue());
        assertEquals("Okul adresi kişisel e-posta olamaz. Başka bir adres yaz.", body.get("detail").textValue());
    }
}
