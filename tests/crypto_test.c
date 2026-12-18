// Unit test for Foldside/Bridge/MLCrypto.c (pairing crypto). Runs on Linux in CI.
#include "MLCrypto.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <openssl/bn.h>
#include <openssl/pkcs12.h>
#include <openssl/x509.h>

static int failures = 0;
#define CHECK(cond)                                                          \
	do {                                                                     \
		if (!(cond)) {                                                       \
			fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
			failures++;                                                      \
		}                                                                    \
	} while (0)

static void test_aes(void) {
	// FIPS-197 appendix C.1
	const uint8_t key[16] = {0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
	                         0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f};
	const uint8_t pt[16] = {0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
	                        0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff};
	const uint8_t ct[16] = {0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30,
	                        0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a};
	uint8_t out[32], back[32], two[32];
	CHECK(mlc_aes128_ecb(1, key, pt, 16, out) == 0);
	CHECK(memcmp(out, ct, 16) == 0);
	CHECK(mlc_aes128_ecb(0, key, out, 16, back) == 0);
	CHECK(memcmp(back, pt, 16) == 0);
	memcpy(two, pt, 16);
	memcpy(two + 16, pt, 16);
	CHECK(mlc_aes128_ecb(1, key, two, 32, out) == 0); // ECB: identical blocks
	CHECK(memcmp(out, ct, 16) == 0 && memcmp(out + 16, ct, 16) == 0);
	CHECK(mlc_aes128_ecb(1, key, pt, 15, out) != 0); // not a block multiple
}

static void test_hash(void) {
	uint8_t h[32];
	mlc_sha256((const uint8_t*)"abc", 3, h);
	const uint8_t expect[4] = {0xba, 0x78, 0x16, 0xbf};
	CHECK(memcmp(h, expect, 4) == 0);
	uint8_t s1[20];
	mlc_sha1((const uint8_t*)"abc", 3, s1);
	const uint8_t expect1[4] = {0xa9, 0x99, 0x3e, 0x36};
	CHECK(memcmp(s1, expect1, 4) == 0);
	uint8_t m[16];
	mlc_md5((const uint8_t*)"abc", 3, m); // RFC 1321: 900150983cd24fb0d6963f7d28e17f72
	const uint8_t expectm[4] = {0x90, 0x01, 0x50, 0x98};
	CHECK(memcmp(m, expectm, 4) == 0);
}

// Apple Screen Sharing auth (RFB type 30): play the server's side and confirm the client's
// encrypted credentials decrypt back to the account name and password. The DH identity
// server_pub^client_priv == client_pub^server_priv holds for any modulus, so the round trip
// validates the exchange, the MD5 key derivation and the AES-ECB credential layout at once.
static void test_apple_dh(void) {
	const size_t len = 64; // 512-bit modulus, like macOS uses
	uint8_t prime[64], server_priv[64];
	for (size_t i = 0; i < len; i++) {
		prime[i] = (uint8_t)(0x9E ^ (i * 7 + 3));
		server_priv[i] = (uint8_t)(0x41 ^ (i * 5 + 1));
	}
	prime[0] |= 0x80; // keep it a full-width, large modulus
	prime[len - 1] |= 0x01;
	const uint16_t generator = 2;

	BN_CTX* ctx = BN_CTX_new();
	BIGNUM* p = BN_bin2bn(prime, (int)len, NULL);
	BIGNUM* g = BN_new();
	BIGNUM* spriv = BN_bin2bn(server_priv, (int)len, NULL);
	BIGNUM* spub = BN_new();
	BN_set_word(g, generator);
	CHECK(BN_mod_exp(spub, g, spriv, p, ctx) == 1); // server public = g^server_priv mod p
	uint8_t server_pub[64];
	CHECK(BN_bn2binpad(spub, server_pub, (int)len) == (int)len);

	uint8_t cipher[128], client_pub[64];
	CHECK(mlc_apple_dh_auth(generator, prime, len, server_pub, "alice", "s3cret!",
	                        cipher, client_pub) == 0);

	// Server side: shared = client_pub^server_priv mod p, then MD5 → AES key.
	BIGNUM* cpub = BN_bin2bn(client_pub, (int)len, NULL);
	BIGNUM* shared = BN_new();
	CHECK(BN_mod_exp(shared, cpub, spriv, p, ctx) == 1);
	uint8_t sharedbuf[64], key[16], plain[128];
	CHECK(BN_bn2binpad(shared, sharedbuf, (int)len) == (int)len);
	mlc_md5(sharedbuf, len, key);
	CHECK(mlc_aes128_ecb(0, key, cipher, 128, plain) == 0);
	CHECK(strcmp((const char*)plain, "alice") == 0);
	CHECK(strcmp((const char*)(plain + 64), "s3cret!") == 0);

	// A bad modulus length is rejected rather than read out of bounds.
	CHECK(mlc_apple_dh_auth(generator, prime, 0, server_pub, "a", "b", cipher, client_pub) != 0);

	BN_free(p);
	BN_free(g);
	BN_clear_free(spriv);
	BN_free(spub);
	BN_clear_free(cpub);
	BN_clear_free(shared);
	BN_CTX_free(ctx);
}

static void test_identity(void) {
	char *cert = NULL, *key = NULL;
	uint8_t* p12 = NULL;
	size_t cl = 0, kl = 0, pl = 0;
	CHECK(mlc_generate_identity(&cert, &cl, &key, &kl, &p12, &pl) == 0);
	if (!cert || !key || !p12) return;
	CHECK(strncmp(cert, "-----BEGIN CERTIFICATE-----", 27) == 0);
	CHECK(strstr(key, "PRIVATE KEY-----") != NULL);
	CHECK(strlen(cert) == cl);

	// DER round trip and subject.
	uint8_t* der = NULL;
	size_t dl = 0;
	CHECK(mlc_pem_to_der(cert, cl, &der, &dl) == 0);
	const unsigned char* dp = der;
	X509* x = d2i_X509(NULL, &dp, (long)dl);
	CHECK(x != NULL);
	if (x) {
		char cn[64] = {0};
		X509_NAME_get_text_by_NID(X509_get_subject_name(x), NID_commonName, cn, sizeof(cn));
		CHECK(strcmp(cn, "NVIDIA GameStream Client") == 0);
		CHECK(X509_get_version(x) == 2);
		X509_free(x);
	}
	mlc_free(der);

	// The PKCS#12 must open with the agreed password and carry a valid MAC.
	const unsigned char* pp = p12;
	PKCS12* p = d2i_PKCS12(NULL, &pp, (long)pl);
	CHECK(p != NULL);
	if (p) {
		CHECK(PKCS12_verify_mac(p, MLC_P12_PASSWORD, -1) == 1);
		EVP_PKEY* pk = NULL;
		X509* pc = NULL;
		CHECK(PKCS12_parse(p, MLC_P12_PASSWORD, &pk, &pc, NULL) == 1);
		CHECK(pk != NULL && pc != NULL);
		EVP_PKEY_free(pk);
		X509_free(pc);
		PKCS12_free(p);
	}

	// Sign / verify.
	const uint8_t msg[16] = {'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'};
	uint8_t* sig = NULL;
	size_t sl = 0;
	CHECK(mlc_sign_sha256(key, kl, msg, sizeof(msg), &sig, &sl) == 0);
	CHECK(sl == 256);
	CHECK(mlc_verify_sha256(cert, cl, msg, sizeof(msg), sig, sl) == 1);
	uint8_t tampered[16];
	memcpy(tampered, msg, 16);
	tampered[0] ^= 1;
	CHECK(mlc_verify_sha256(cert, cl, tampered, sizeof(tampered), sig, sl) == 0);
	mlc_free(sig);

	// Certificate signature (2048-bit RSA → 256 bytes).
	uint8_t* csig = NULL;
	size_t csl = 0;
	CHECK(mlc_cert_signature(cert, cl, &csig, &csl) == 0);
	CHECK(csl == 256);
	mlc_free(csig);

	// Garbage input fails cleanly.
	CHECK(mlc_pem_to_der("nope", 4, &der, &dl) != 0);
	CHECK(mlc_verify_sha256("nope", 4, msg, 16, msg, 16) == 0);

	mlc_free(cert);
	mlc_free(key);
	mlc_free(p12);
}

static void test_random(void) {
	uint8_t a[16] = {0}, b[16] = {0};
	CHECK(mlc_random(a, 16) == 0);
	CHECK(mlc_random(b, 16) == 0);
	CHECK(memcmp(a, b, 16) != 0);
}

int main(void) {
	test_aes();
	test_hash();
	test_apple_dh();
	test_random();
	test_identity();
	if (failures) {
		fprintf(stderr, "%d check(s) failed\n", failures);
		return 1;
	}
	printf("crypto_test: all checks passed\n");
	return 0;
}
