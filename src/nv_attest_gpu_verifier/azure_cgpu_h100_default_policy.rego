# This policy is derived from NVIDIA's allow_trust_outpost_ocsp.rego.
# It intentionally removes the OCSP nonce-match requirement for cached responses
# to accommodate Azure THIM cache behavior. This is a security-relevant change
# from the upstream NVIDIA default policy and should be reviewed carefully.
# Like the legacy Python verifier, it also accepts verified OCSP responses up to
# ocsp_grace_period_days after they expire. This does not permit revoked/unknown
# certificates, invalid responses, or missing/malformed expiration claims.
# It keeps NVIDIA's default opaque-data check.
package policy
import future.keywords.every

default nv_match := false
ocsp_grace_period_days := 14

nv_match {
    count(input) > 0
    every claim in input {
        validate_claim_by_device_type(claim)
    }
}

validate_claim_by_device_type(claim) {
    claim["x-nvidia-device-type"] == "gpu"
    validate_gpu_claims(claim)
}

validate_claim_by_device_type(claim) {
    claim["x-nvidia-device-type"] == "nvswitch"
    validate_switch_claims(claim)
}

validate_gpu_claims(claims) {
    check_measurements_match(claims)
    check_gpu_ar_cert_chain(claims)
    check_gpu_driver_rim_cert_chain(claims)
    check_gpu_vbios_rim_cert_chain(claims)
    check_opaque_data_match(claims)
}

validate_switch_claims(claims) {
    check_measurements_match(claims)
    check_switch_ar_cert_chain(claims)
    check_switch_bios_rim_cert_chain(claims)
}

check_measurements_match(claims) {
    claims.measres == "success"
}

check_opaque_data_match(claims) {
    object.get(claims, "x-nvidia-mismatch-opaque-data-records", null) == null
}

check_gpu_ar_cert_chain(claims) {
    cert_chain := claims["x-nvidia-gpu-attestation-report-cert-chain"]
    check_cert_chain(cert_chain)
}

check_gpu_driver_rim_cert_chain(claims) {
    cert_chain := claims["x-nvidia-gpu-driver-rim-cert-chain"]
    check_cert_chain(cert_chain)
}

check_gpu_vbios_rim_cert_chain(claims) {
    cert_chain := claims["x-nvidia-gpu-vbios-rim-cert-chain"]
    check_cert_chain(cert_chain)
}

check_switch_ar_cert_chain(claims) {
    cert_chain := claims["x-nvidia-switch-attestation-report-cert-chain"]
    check_cert_chain(cert_chain)
}

check_switch_bios_rim_cert_chain(claims) {
    cert_chain := claims["x-nvidia-switch-bios-rim-cert-chain"]
    check_cert_chain(cert_chain)
}

check_cert_chain(cert_chain) {
    cert_chain["x-nvidia-cert-status"] == "valid"
    cert_chain["x-nvidia-cert-ocsp-status"] == "good"
    cert_chain["x-nvidia-cert-ocsp-response-valid"] == true
    expiration_ns := time.parse_rfc3339_ns(cert_chain["x-nvidia-cert-ocsp-expiration-time"])
    time.now_ns() <= expiration_ns + ocsp_grace_period_days * 86400000000000
}
