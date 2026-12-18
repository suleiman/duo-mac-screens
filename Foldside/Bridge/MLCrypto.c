// MLCrypto.c — see MLCrypto.h. Follows the GameStream client conventions used by
// Moonlight (moonlight-ios CryptoManager/mkcert), which Sunshine expects.

#include "MLCrypto.h"

#include <stdlib.h>
#include <string.h>

#include <openssl/bio.h>
#include <openssl/bn.h>
#include <openssl/buffer.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/rand.h>
#include <openssl/rsa.h>
#include <openssl/sha.h>
#include <openssl/x509.h>

static int bio_to_buffer(BIO* bio, void** out, size_t* out_len, int nul_terminate) {
	BUF_MEM* mem = NULL;
	BIO_get_mem_ptr(bio, &mem);
	if (!mem || mem->length == 0) return -1;
	char* p = malloc(mem->length + (nul_terminate ? 1 : 0));
	if (!p) return -1;
	memcpy(p, mem->data, mem->length);
	if (nul_terminate) p[mem->length] = 0;
	*out = p;
	*out_len = mem->length;
	return 0;
}

static X509* read_cert(const char* pem, size_t len) {
	BIO* bio = BIO_new_mem_buf(pem, (int)len);
	if (!bio) return NULL;
	X509* x = PEM_read_bio_X509(bio, NULL, NULL, NULL);
	BIO_free(bio);
	return x;
}

int mlc_generate_identity(char** cert_pem, size_t* cert_pem_len,
                          char** key_pem, size_t* key_pem_len,
                          uint8_t** p12_out, size_t* p12_len) {
	int rc = -1;
	EVP_PKEY* pk = NULL;
	X509* cert = NULL;
	PKCS12* p12 = NULL;
	BIO *bc = NULL, *bk = NULL, *bp = NULL;
	*cert_pem = NULL;
	*key_pem = NULL;
	*p12_out = NULL;

	EVP_PKEY_CTX* ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, NULL);
	if (!ctx || EVP_PKEY_keygen_init(ctx) <= 0 || EVP_PKEY_CTX_set_rsa_keygen_bits(ctx, 2048) <= 0 ||
	    EVP_PKEY_keygen(ctx, &pk) <= 0) {
		EVP_PKEY_CTX_free(ctx);
		goto out;
	}
	EVP_PKEY_CTX_free(ctx);

	cert = X509_new();
	if (!cert) goto out;
	X509_set_version(cert, 2);
	ASN1_INTEGER_set(X509_get_serialNumber(cert), 0);
	X509_gmtime_adj(X509_getm_notBefore(cert), 0);
	X509_gmtime_adj(X509_getm_notAfter(cert), 60L * 60 * 24 * 365 * 20);
	X509_set_pubkey(cert, pk);
	X509_NAME* name = X509_get_subject_name(cert);
	X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC, (const unsigned char*)"NVIDIA GameStream Client", -1, -1, 0);
	X509_set_issuer_name(cert, name);
	if (X509_sign(cert, pk, EVP_sha256()) <= 0) goto out;

	// iOS only imports PKCS#12 with 3DES key encryption and a SHA-1 MAC.
	p12 = PKCS12_create(MLC_P12_PASSWORD, "GameStream", pk, cert, NULL,
	                    NID_pbe_WithSHA1And3_Key_TripleDES_CBC, -1 /* no cert encryption */, 2048,
	                    -1 /* no automatic MAC */, 0);
	if (!p12) goto out;
	if (PKCS12_set_mac(p12, MLC_P12_PASSWORD, -1, NULL, 0, 1, EVP_sha1()) != 1) goto out;

	bc = BIO_new(BIO_s_mem());
	bk = BIO_new(BIO_s_mem());
	bp = BIO_new(BIO_s_mem());
	if (!bc || !bk || !bp) goto out;
	if (PEM_write_bio_X509(bc, cert) != 1) goto out;
	if (PEM_write_bio_PrivateKey(bk, pk, NULL, NULL, 0, NULL, NULL) != 1) goto out;
	if (i2d_PKCS12_bio(bp, p12) != 1) goto out;

	if (bio_to_buffer(bc, (void**)cert_pem, cert_pem_len, 1) != 0) goto out;
	if (bio_to_buffer(bk, (void**)key_pem, key_pem_len, 1) != 0) goto out;
	if (bio_to_buffer(bp, (void**)p12_out, p12_len, 0) != 0) goto out;
	rc = 0;

out:
	if (rc != 0) {
		free(*cert_pem);
		free(*key_pem);
		free(*p12_out);
		*cert_pem = NULL;
		*key_pem = NULL;
		*p12_out = NULL;
	}
	BIO_free(bc);
	BIO_free(bk);
	BIO_free(bp);
	PKCS12_free(p12);
	X509_free(cert);
	EVP_PKEY_free(pk);
	return rc;
}

int mlc_pem_to_der(const char* pem, size_t pem_len, uint8_t** der, size_t* der_len) {
	*der = NULL;
	X509* x = read_cert(pem, pem_len);
	if (!x) return -1;
	unsigned char* buf = NULL;
	int n = i2d_X509(x, &buf); // OpenSSL allocates
	X509_free(x);
	if (n <= 0) return -1;
	*der = malloc((size_t)n);
	if (!*der) {
		OPENSSL_free(buf);
		return -1;
	}
	memcpy(*der, buf, (size_t)n);
	*der_len = (size_t)n;
	OPENSSL_free(buf);
	return 0;
}

int mlc_cert_signature(const char* pem, size_t pem_len, uint8_t** sig, size_t* sig_len) {
	*sig = NULL;
	X509* x = read_cert(pem, pem_len);
	if (!x) return -1;
	const ASN1_BIT_STRING* s = NULL;
	X509_get0_signature(&s, NULL, x);
	int rc = -1;
	if (s && s->length > 0) {
		*sig = malloc((size_t)s->length);
		if (*sig) {
			memcpy(*sig, s->data, (size_t)s->length);
			*sig_len = (size_t)s->length;
			rc = 0;
		}
	}
	X509_free(x);
	return rc;
}

int mlc_sign_sha256(const char* key_pem, size_t key_pem_len, const uint8_t* data, size_t data_len,
                    uint8_t** sig, size_t* sig_len) {
	*sig = NULL;
	BIO* bio = BIO_new_mem_buf(key_pem, (int)key_pem_len);
	if (!bio) return -1;
	EVP_PKEY* pk = PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL);
	BIO_free(bio);
	if (!pk) return -1;

	int rc = -1;
	EVP_MD_CTX* md = EVP_MD_CTX_new();
	size_t len = 0;
	if (md && EVP_DigestSignInit(md, NULL, EVP_sha256(), NULL, pk) == 1 &&
	    EVP_DigestSignUpdate(md, data, data_len) == 1 && EVP_DigestSignFinal(md, NULL, &len) == 1) {
		*sig = malloc(len);
		if (*sig && EVP_DigestSignFinal(md, *sig, &len) == 1) {
			*sig_len = len;
			rc = 0;
		} else {
			free(*sig);
			*sig = NULL;
		}
	}
	EVP_MD_CTX_free(md);
	EVP_PKEY_free(pk);
	return rc;
}

int mlc_verify_sha256(const char* cert_pem, size_t cert_pem_len, const uint8_t* data, size_t data_len,
                      const uint8_t* sig, size_t sig_len) {
	X509* x = read_cert(cert_pem, cert_pem_len);
	if (!x) return 0;
	EVP_PKEY* pub = X509_get_pubkey(x);
	X509_free(x);
	if (!pub) return 0;
	int ok = 0;
	EVP_MD_CTX* md = EVP_MD_CTX_new();
	if (md && EVP_DigestVerifyInit(md, NULL, EVP_sha256(), NULL, pub) == 1 &&
	    EVP_DigestVerifyUpdate(md, data, data_len) == 1) {
		ok = EVP_DigestVerifyFinal(md, sig, sig_len) == 1;
	}
	EVP_MD_CTX_free(md);
	EVP_PKEY_free(pub);
	return ok;
}

int mlc_aes128_ecb(int encrypt, const uint8_t key[16], const uint8_t* in, size_t len, uint8_t* out) {
	if (len % 16 != 0) return -1;
	EVP_CIPHER_CTX* c = EVP_CIPHER_CTX_new();
	if (!c) return -1;
	int rc = -1, n = 0, fin = 0;
	if (EVP_CipherInit_ex(c, EVP_aes_128_ecb(), NULL, key, NULL, encrypt ? 1 : 0) == 1) {
		EVP_CIPHER_CTX_set_padding(c, 0);
		if (EVP_CipherUpdate(c, out, &n, in, (int)len) == 1 && EVP_CipherFinal_ex(c, out + n, &fin) == 1 &&
		    (size_t)(n + fin) == len) {
			rc = 0;
		}
	}
	EVP_CIPHER_CTX_free(c);
	return rc;
}

void mlc_sha256(const uint8_t* data, size_t len, uint8_t out[32]) { SHA256(data, len, out); }

void mlc_sha1(const uint8_t* data, size_t len, uint8_t out[20]) { SHA1(data, len, out); }

void mlc_md5(const uint8_t* data, size_t len, uint8_t out[16]) {
	unsigned int n = 16;
	// EVP (not the deprecated MD5() macro) so this stays clean under -Werror with OpenSSL 3.
	(void)EVP_Digest(data, len, out, &n, EVP_md5(), NULL);
}

int mlc_apple_dh_auth(uint16_t generator,
                      const uint8_t* prime, size_t prime_len,
                      const uint8_t* server_pub,
                      const char* username, const char* password,
                      uint8_t out_credentials[128],
                      uint8_t* out_client_pub) {
	if (prime_len == 0 || prime_len > 1024) return -1;
	int rc = -1;
	BN_CTX* ctx = BN_CTX_new();
	BIGNUM* p = BN_new();
	BIGNUM* g = BN_new();
	BIGNUM* priv = BN_new();
	BIGNUM* pub = BN_new();
	BIGNUM* peer = BN_new();
	BIGNUM* shared = BN_new();
	uint8_t* privbuf = malloc(prime_len);
	uint8_t sharedbuf[1024];
	uint8_t aeskey[16];
	uint8_t creds[128];
	if (!ctx || !p || !g || !priv || !pub || !peer || !shared || !privbuf) goto out;

	if (!BN_bin2bn(prime, (int)prime_len, p)) goto out;
	if (!BN_set_word(g, generator)) goto out;
	if (!BN_bin2bn(server_pub, (int)prime_len, peer)) goto out;

	// A random private exponent the width of the modulus; its exact range doesn't matter.
	if (mlc_random(privbuf, prime_len) != 0) goto out;
	if (!BN_bin2bn(privbuf, (int)prime_len, priv)) goto out;

	if (!BN_mod_exp(pub, g, priv, p, ctx)) goto out;        // client public = g^priv mod p
	if (!BN_mod_exp(shared, peer, priv, p, ctx)) goto out;  // shared = server_pub^priv mod p

	if (BN_bn2binpad(shared, sharedbuf, (int)prime_len) < 0) goto out;
	mlc_md5(sharedbuf, prime_len, aeskey);

	if (mlc_random(creds, 128) != 0) goto out;
	{
		size_t ul = username ? strnlen(username, 63) : 0;
		memcpy(creds, username, ul);
		creds[ul] = 0;
		size_t pl = password ? strnlen(password, 63) : 0;
		memcpy(creds + 64, password, pl);
		creds[64 + pl] = 0;
	}
	if (mlc_aes128_ecb(1, aeskey, creds, 128, out_credentials) != 0) goto out;
	if (BN_bn2binpad(pub, out_client_pub, (int)prime_len) < 0) goto out;
	rc = 0;

out:
	if (privbuf) {
		OPENSSL_cleanse(privbuf, prime_len);
		free(privbuf);
	}
	OPENSSL_cleanse(creds, sizeof(creds));
	OPENSSL_cleanse(sharedbuf, sizeof(sharedbuf));
	OPENSSL_cleanse(aeskey, sizeof(aeskey));
	BN_free(p);
	BN_free(g);
	BN_clear_free(priv);
	BN_free(pub);
	BN_free(peer);
	BN_clear_free(shared);
	BN_CTX_free(ctx);
	return rc;
}

int mlc_random(uint8_t* buf, size_t len) { return RAND_bytes(buf, (int)len) == 1 ? 0 : -1; }

void mlc_free(void* p) { free(p); }
