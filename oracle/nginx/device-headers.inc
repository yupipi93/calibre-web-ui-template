# What the device service gets: these headers and nothing else. An allow-list, not a list of things to blank, so Cookie,
# X-Goog-IAP-JWT-Assertion and every identity header of proxy-headers.inc are dropped, and so is one invented tomorrow.
proxy_http_version 1.1;
proxy_pass_request_headers off;
proxy_pass_request_body    off;
proxy_set_header Host               koreader.multitecua.com;
proxy_set_header Connection         "";
proxy_set_header Content-Length     "";
proxy_set_header Authorization      $http_authorization;
proxy_set_header Range              $http_range;
proxy_set_header If-Range           $http_if_range;
proxy_set_header X-Device-Client-Ip $http_x_device_client_ip;
proxy_connect_timeout 5s;
proxy_next_upstream   off;
proxy_redirect        off;
