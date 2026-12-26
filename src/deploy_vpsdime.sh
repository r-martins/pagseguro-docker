#!/bin/bash
deployLock="/var/www/pagseguro-docker/src/var/.deploy.lock"
magentoDir="/var/www/pagseguro-docker/src"

# The post-reset re-exec must keep the lock created by the first invocation.
# Checking the lock again would exit immediately and leave maintenance mode on.
if [ "${DEPLOY_POST_RESET:-}" != 1 ]; then
	# Remove deploy.lock if it's older than 1 day
	if [ -f $deployLock ]
	then
		lockAge=$(($(date +%s) - $(stat -f%m "$deployLock" 2>/dev/null || stat -c %Y "$deployLock")))
		if [ $lockAge -gt 86400 ]
		then
			echo "Deploy lock is older than 1 day. Removing stale lock file."
			rm -f $deployLock
		else
			echo "Deploy is locked by another process."
			exit 1
		fi
	fi

	touch $deployLock

	echo "=========================================="
	echo "Deploy iniciado em: $(date '+%Y-%m-%d %H:%M:%S')"
	echo "=========================================="

	cd $magentoDir
	bin/magento maintenance:enable
	git fetch origin
	git checkout master
	git reset --hard origin/master
	# Reload this script after reset so composer/patch steps from the latest commit always run
	# (a long-lived bash process would otherwise keep an older on-disk deploy script in memory).
	export DEPLOY_POST_RESET=1
	exec /bin/bash "$0" "$@"
fi

cd $magentoDir
# If the re-exec loaded a script that aborted on the lock, recover by continuing here.
if [ ! -f "$deployLock" ]; then
	touch "$deployLock"
fi
mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 < ../pagseguro_exemplo_m2.sql
mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "UPDATE core_config_data set value='localhost' where path = 'catalog/search/opensearch_server_hostname';"
# The dump ships sales_invoice up to 000000009 and sales_order up to 000000048, but the sequence_* counters
# are behind them. Without this, the first paid order / new order fails with
# "Duplicate entry '0000000XX-1' for key 'SALES_INVOICE_INCREMENT_ID_STORE_ID'" (unique constraint violation).
# Bump the counters past the highest increment_id stored in the dump (invoice: 9 -> 10, order: 48 -> 49).
mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e "ALTER TABLE sequence_invoice_1 AUTO_INCREMENT = 10; ALTER TABLE sequence_order_1 AUTO_INCREMENT = 49;"
# Clear cache before config:set so old base URLs from dump are not used
redis-cli flushall
bin/magento cache:flush 2>/dev/null || true
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('catalog/search/engine','opensearch');"
../n98-magerun2.phar db:query "REPLACE INTO core_config_data SET scope = 'default', scope_id = 0, path = 'payment/ricardomartins_pagbank/public_key', value = 'MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAr+ZqgD892U9/HXsa7XqBZUayPquAfh9xx4iwUbTSUAvTlmiXFQNTp0Bvt/5vK2FhMj39qSv1zi2OuBjvW38q1E374nzx6NNBL5JosV0+SDINTlCG0cmigHuBOyWzYmjgca+mtQu4WczCaApNaSuVqgb8u7Bd9GCOL4YJotvV5+81frlSwQXralhwRzGhj/A57CGPgGKiuPT+AOGmykIGEZsSD9RKkyoKIoc0OS8CPIzdBOtTQCIwrLn2FxI83Clcg55W8gkFSOS6rWNbG5qFZWMll6yl02HtunalHmUlRUL66YeGXdMDC2PuRcmZbGO5a/2tbVppW6mfSWG3NPRpgwIDAQAB', updated_at = '2025-04-15 01:28:41';"
../n98-magerun2.phar db:query "REPLACE INTO core_config_data SET scope = 'default', scope_id = 0, path = 'payment/ricardomartins_pagbank/connect_key', value = 'CONVDSANDBOX3056B1FEE99ECD02B5F9E60C2EC9', updated_at = '2025-11-10 22:26:15';"

rm -rf vendor
/usr/bin/php8.3 -dmemory_limit=-1 /usr/local/bin/composer install --ignore-platform-reqs
/usr/bin/php8.3 -dmemory_limit=-1 /usr/local/bin/composer require ricardomartins/pagbank-magento2 --ignore-platform-reqs --no-cache
# vendor/ is rebuilt above, so Adobe isolated patches and the StyleSmuggler hotfix must be reapplied on every reset.
echo "Applying Magento security patches from m2-hotfixes/"
for patchFile in m2-hotfixes/*.patch; do
	if [ -f "$patchFile" ]; then
		echo "  $patchFile"
		if ! patch -p1 --forward --batch < "$patchFile"; then
			echo "Failed to apply $patchFile"
			rm -f $deployLock
			exit 1
		fi
	fi
done
#git submodule update --recursive
/usr/bin/php8.3 bin/magento setup:upgrade
bin/magento deploy:mode:set --skip-compilation production
bin/magento module:disable Magento_AdminNotification Magento_NewRelicReporting Magento_GoogleAnalytics Magento_GoogleAdwords Magento_Fedex Magento_SwaggerWebapi Magento_SwaggerWebapiAsync Magento_Swagger Magento_GoogleOptimizer Magento_TwoFactorAuth PayPal_Braintree Magento_ApplicationPerformanceMonitorNewRelic Magento_GraphQlNewRelic
bin/magento config:set --lock-env web/unsecure/base_url https://demo-m2.pbintegracoes.com/
bin/magento config:set --lock-env web/secure/base_url https://demo-m2.pbintegracoes.com/
bin/magento config:set --lock-env web/cookie/cookie_domain demo-m2.pbintegracoes.com
bin/magento config:set checkout/options/guest_checkout 1
bin/magento config:set checkout/options/enable_guest_checkout_login 1
# Force update base URLs in all scopes (website/store) to avoid old values from dump
mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e "UPDATE core_config_data SET value='https://demo-m2.pbintegracoes.com/' WHERE path IN ('web/unsecure/base_url', 'web/secure/base_url');"
# Replace {{MEDIA_URL}} placeholder in design/head/includes (dump has literal placeholder that isn't resolved)
mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e "UPDATE core_config_data SET value = REPLACE(value, '{{MEDIA_URL}}', 'https://demo-m2.pbintegracoes.com/media/') WHERE path = 'design/head/includes' AND value LIKE '%{{MEDIA_URL}}%';"
bin/magento config:set --lock-env customer/address/street_lines 4
bin/magento config:set --lock-env system/smtp/disable 1
bin/magento config:set --lock-env admin/security/password_is_forced 0
#pagbank 4.x
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, scope, scope_id, value) VALUES ('payment/ricardomartins_pagbank/public_key', 'default', 0, 'MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAr+ZqgD892U9/HXsa7XqBZUayPquAfh9xx4iwUbTSUAvTlmiXFQNTp0Bvt/5vK2FhMj39qSv1zi2OuBjvW38q1E374nzx6NNBL5JosV0+SDINTlCG0cmigHuBOyWzYmjgca+mtQu4WczCaApNaSuVqgb8u7Bd9GCOL4YJotvV5+81frlSwQXralhwRzGhj/A57CGPgGKiuPT+AOGmykIGEZsSD9RKkyoKIoc0OS8CPIzdBOtTQCIwrLn2FxI83Clcg55W8gkFSOS6rWNbG5qFZWMll6yl02HtunalHmUlRUL66YeGXdMDC2PuRcmZbGO5a/2tbVppW6mfSWG3NPRpgwIDAQAB');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, scope, scope_id, value) VALUES ('payment/ricardomartins_pagbank/connect_key', 'default', 0, 'CONSANDBOX8F1E5FEC013685993973759AC5E79F');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_cc/active', '1');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_boleto/active', '1');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_pix/active', '1');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_cc/sort_order', '10');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_boleto/sort_order', '20');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_pix/sort_order', '30');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_cc_vault/active', '1');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_cc/title', 'Cartão de Crédito - via PagBank');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_cc/soft_descriptor', 'PagBankIntegracoes');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_cc/installments_options', 'external');"
#mysql -u pagbank_m2 -ppagbank_m2_pass -D pagbank_m2 -e  "INSERT INTO core_config_data (path, value) VALUES ('payment/ricardomartins_pagbank_cc/enable_installments_limit', '0');"

bin/magento config:set payment/ricardomartins_pagbank_cc/active 1
bin/magento config:set payment/ricardomartins_pagbank_boleto/active 1
bin/magento config:set payment/ricardomartins_pagbank_pix/active 1
bin/magento config:set payment/ricardomartins_pagbank_cc/sort_order 10
bin/magento config:set payment/ricardomartins_pagbank_boleto/sort_order 20
bin/magento config:set payment/ricardomartins_pagbank_pix/sort_order 30
# Demo storefront: drop the PagBank brand from the method titles (module defaults still say "PagBank …").
bin/magento config:set payment/ricardomartins_pagbank_cc/title "Cartão de Crédito"
bin/magento config:set payment/ricardomartins_pagbank_boleto/title "Boleto"
bin/magento config:set payment/ricardomartins_pagbank_pix/title "PIX"

redis-cli flushall
bin/magento indexer:set-mode schedule
bin/magento setup:upgrade
bin/magento setup:di:compile
# Remove old static files to avoid wrong baseUrl in requirejs-config.js
rm -rf pub/static/frontend pub/static/_cache pub/static/_requirejs
bin/magento setup:static-content:deploy pt_BR en_US --force
# Remove old product image cache (wrong version) so images use correct paths
rm -rf pub/media/catalog/product/cache
# Regenerate product images in sync mode (-a = async requires queue consumer; sync generates during deploy)
bin/magento catalog:images:resize -a
# Ensure web server can write to var (logs) and pub/media (image cache generation)
chmod -R 775 var pub/media generated 2>/dev/null || true
bin/magento maintenance:disable
bin/magento cache:enable
# Reset OPcache (no sudo: clears CLI opcache; FPM workers keep their cache until restart)
/usr/bin/php8.3 -r "if (function_exists('opcache_reset')) { opcache_reset(); }" 2>/dev/null || true

echo "=========================================="
echo "Deploy finalizado em: $(date '+%Y-%m-%d %H:%M:%S')"
echo "=========================================="

rm -f $deployLock
