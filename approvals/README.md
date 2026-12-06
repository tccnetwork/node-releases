# Validator approvals

One file per approved application: `<staking_address>.json`, published by TCC with
`approve-validator.sh`. The signing page (`/wallet/validator.html`) reads it and signs the
`StakeRegisterV2` only when it matches the link the applicant's own node dashboard made
(same payout address, same node-key fingerprint) and the owner wallet is in that browser.

An approval moves no coins and signs nothing. Removing the file withdraws an approval
that has not been used yet.
