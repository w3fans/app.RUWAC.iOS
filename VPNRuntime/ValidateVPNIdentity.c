#include <ctype.h>
#include <limits.h>
#include <stddef.h>
#include <string.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

static int reject_password(char *buffer, int length, int writing, void *context)
{
    (void)buffer;
    (void)length;
    (void)writing;
    (void)context;
    return 0;
}

static BIO *read_pem(const unsigned char *bytes, size_t length)
{
    if (!bytes || length == 0 || length > INT_MAX)
        return NULL;
    return BIO_new_mem_buf(bytes, (int)length);
}

static int current_certificate(const X509 *certificate)
{
    return certificate &&
        X509_cmp_current_time(X509_get0_notBefore(certificate)) < 0 &&
        X509_cmp_current_time(X509_get0_notAfter(certificate)) > 0;
}

int ruwac_validate_vpn_authorities(const unsigned char *authorities, size_t length)
{
    BIO *source = read_pem(authorities, length);
    if (!source) return 0;
    int certificates = 0;
    int accepted = 0;
    for (;;) {
        char *remaining = NULL;
        const long bytes = BIO_get_mem_data(source, &remaining);
        long offset = 0;
        while (offset < bytes && isspace((unsigned char)remaining[offset])) ++offset;
        if (offset == bytes) {
            accepted = certificates > 0;
            break;
        }
        static const char start[] = "-----BEGIN CERTIFICATE-----";
        if (certificates == 32 || bytes - offset < (long)sizeof(start) - 1 ||
            strncmp(remaining + offset, start, sizeof(start) - 1) != 0) break;
        X509 *certificate = PEM_read_bio_X509(source, NULL, reject_password, NULL);
        const int valid = current_certificate(certificate) && X509_check_ca(certificate) > 0;
        X509_free(certificate);
        if (!valid) break;
        ++certificates;
    }
    BIO_free(source);
    return accepted;
}

int ruwac_validate_vpn_identity(const unsigned char *certificate, size_t certificate_length,
                                const unsigned char *private_key, size_t key_length)
{
    BIO *certificate_source = read_pem(certificate, certificate_length);
    BIO *key_source = read_pem(private_key, key_length);
    X509 *client = NULL;
    EVP_PKEY *identity = NULL;
    int valid = 0;
    if (!certificate_source || !key_source)
        goto finish;
    client = PEM_read_bio_X509(certificate_source, NULL, reject_password, NULL);
    identity = PEM_read_bio_PrivateKey(key_source, NULL, reject_password, NULL);
    if (current_certificate(client) && identity) {
        valid = X509_check_private_key(client, identity) == 1;
    }

finish:
    EVP_PKEY_free(identity);
    X509_free(client);
    BIO_free(key_source);
    BIO_free(certificate_source);
    return valid;
}
