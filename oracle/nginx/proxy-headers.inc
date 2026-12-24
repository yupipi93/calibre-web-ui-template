# Contract C2/C3 at the edge (A3-06). The gate already rebuilds every request from an allow-list;
# this is the second layer: a constant Host, the client IP only from the gate's X-Books-Client-Ip,
# and every identity- or proxy-like header the client could have sent blanked ("" = not sent).
# X-Goog-IAP-JWT-Assertion is passed through untouched: the app verifies it itself (C1, D2).
proxy_http_version 1.1;
proxy_set_header Host                         books.multitecua.com;
proxy_set_header Connection                   "";
proxy_set_header X-Forwarded-For              $http_x_books_client_ip;
proxy_set_header X-Real-IP                    $http_x_books_client_ip;
proxy_set_header X-Forwarded-Proto            https;
proxy_set_header X-Scheme                     https;
proxy_set_header X-Forwarded-Host             books.multitecua.com;
proxy_set_header X-Forwarded-Port             443;
proxy_set_header X-Books-Client-Ip            "";
proxy_set_header Forwarded                    "";
proxy_set_header X-Forwarded-Prefix           "";
proxy_set_header X-Forwarded-Server           "";
proxy_set_header X-Forwarded-User             "";
proxy_set_header X-Forwarded-Email            "";
proxy_set_header X-Forwarded-Preferred-Username "";
proxy_set_header X-Forwarded-Groups           "";
proxy_set_header X-Script-Name                "";
proxy_set_header X-Original-URL               "";
proxy_set_header X-Rewrite-URL                "";
proxy_set_header Authorization                "";
proxy_set_header Proxy-Authorization          "";
proxy_set_header X-Serverless-Authorization   "";
proxy_set_header X-Remote-User                "";
proxy_set_header Remote-User                  "";
proxy_set_header X-Auth-Request-User          "";
proxy_set_header X-Auth-Request-Email         "";
proxy_set_header X-Goog-Authenticated-User-Email "";
proxy_set_header X-Goog-Authenticated-User-Id "";
