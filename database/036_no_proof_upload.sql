-- Hosts no longer upload proof files; they send screenshots on WhatsApp. Admin review (verification_required) stays on.
update service_plans set host_proof_required = false where host_proof_required;
