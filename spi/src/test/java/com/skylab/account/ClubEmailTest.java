package com.skylab.account;

import org.junit.jupiter.api.Test;

import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

/** The Club e-mail's two rules (ortak-kutu 29, ADR-0100's addendum of 2026-12-03). */
class ClubEmailTest {

    private static final String CLUB = "yildizskylab.com";

    @Test
    void theClubDomainComesFromTheEnvironmentAndDefaultsToTheClubs() {
        assertEquals(CLUB, ClubEmail.resolveDomain(Map.of()));
        assertEquals(CLUB, ClubEmail.resolveDomain(Map.of(ClubEmail.DOMAIN_ENV, "  ")));
        assertEquals("sandbox.example.org", ClubEmail.resolveDomain(Map.of(ClubEmail.DOMAIN_ENV, " Sandbox.Example.ORG ")));
        assertEquals(CLUB, ClubEmail.domain(), "the test JVM has no SKY_CLUB_EMAIL_DOMAIN");
    }

    @Test
    void aMalformedClubDomainStopsTheServer() {
        for (String bad : new String[] {"yildizskylab", "yıldızskylab.com", "@yildizskylab.com", "yildiz skylab.com",
                "-yildizskylab.com", "yildizskylab.com."}) {
            assertThrows(IllegalStateException.class, () -> ClubEmail.resolveDomain(Map.of(ClubEmail.DOMAIN_ENV, bad)), bad);
        }
    }

    // K7: what a Personal e-mail, a Self-registration address or a Primary e-mail may not be.
    @Test
    void theClubDomainAndEverySubdomainAreTheClubsInAnyCase() {
        for (String address : new String[] {
                "ada@yildizskylab.com", "Ada@YildizSkyLab.COM", "ada@mail.yildizskylab.com", "ada@a.b.yildizskylab.com",
                "ada@yildizskylab.com.", "\"a@b\"@yildizskylab.com", "x+tag@yildizskylab.com"}) {
            assertTrue(ClubEmail.isClubDomain(address, CLUB), address);
        }
        for (String address : new String[] {
                "ada@notyildizskylab.com", "ada@yildizskylab.com.example.org", "ada@yildizskylab.co", "ada@example.org",
                "yildizskylab.com", "\"x@yildizskylab.com\"@gmail.com", "", null}) {
            assertFalse(ClubEmail.isClubDomain(address, CLUB), String.valueOf(address));
        }
    }

    // core #523's strictness: the check runs on the domain as a mail server sees it (IDNA toASCII),
    // so a look-alike that would be delivered to the club's shared mailbox is the club's too.
    @Test
    void unicodeLookAlikesOfTheClubDomainAreTheClubsToo() {
        for (String address : new String[] {
                "x@ｙildizskylab.com",           // fullwidth y
                "x@yildizskylab．com",           // fullwidth full stop
                "x@yildizskylab。com",           // ideographic full stop
                "x@yildizskylab.com​",          // zero-width space
                "x@yildiz­skylab.com",          // soft hyphen
                "x@MAIL．ＹILDIZSKYLAB.COM"}) { // subdomain, fullwidth capital Y
            assertTrue(ClubEmail.isClubDomain(address, CLUB), address);
        }
        // Other domains: the dotless and dotted Turkish i make punycode names of their own.
        for (String address : new String[] {"x@yıldızskylab.com", "x@yİldizskylab.com"}) {
            assertFalse(ClubEmail.isClubDomain(address, CLUB), address);
        }
    }

    // K8/K9: a Club e-mail value is lowercase ASCII on exactly the club's domain.
    @Test
    void aClubAddressIsAsciiOnExactlyTheClubDomainAndLowercased() {
        assertEquals("ada.lovelace@yildizskylab.com", ClubEmail.address(" Ada.Lovelace@YildizSkyLab.COM ", CLUB));
        assertEquals("ada-nur.kaya2@yildizskylab.com", ClubEmail.address("ada-nur.kaya2@yildizskylab.com", CLUB));
        for (String value : new String[] {
                "ada@mail.yildizskylab.com", "ada@yildizskylab.com.", "ada@example.org", "@yildizskylab.com",
                "ada@b@yildizskylab.com", "ada lovelace@yildizskylab.com", "\"ada\"@yildizskylab.com",
                "ada@ｙildizskylab.com", "ada@yildizskylab。com", "ada@yildizskylab.com​",
                "àda@yildizskylab.com", "çağla@yildizskylab.com", "ADA@YİLDİZSKYLAB.COM",
                "a".repeat(ClubEmail.MAX_LOCAL_PART_LENGTH + 1) + "@yildizskylab.com", "yildizskylab.com", ""}) {
            assertNull(ClubEmail.address(value, CLUB), value);
        }
        assertNull(ClubEmail.address(null, CLUB));
    }

    @Test
    void anAccountHoldsAClubEmailOnlyWhenTheStoredValueIsOne() {
        assertEquals("ada@yildizskylab.com", ClubEmail.of("Ada@yildizskylab.com"));
        assertNull(ClubEmail.of(null));
        assertNull(ClubEmail.of("   "));
        assertNull(ClubEmail.of("ada@example.org"));
    }
}
