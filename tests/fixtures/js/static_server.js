// Serves the files of the folder in argv[2] on 127.0.0.1, as a dev server
// such as Vite does, so a Chrome debug spec maps URLs through webRoot. It
// writes the port, which the OS picks, to stdout.
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');

const HOST = '127.0.0.1';
const ANY_FREE_PORT = 0;
const CONTENT_TYPES = {
  '.html': 'text/html',
  '.js': 'text/javascript',
  '.map': 'application/json',
};

const root = path.resolve(process.argv[2]);

const server = http.createServer((request, response) => {
  const urlPath = decodeURIComponent(new URL(request.url, `http://${HOST}`).pathname);
  const file = path.join(root, urlPath);
  if (!file.startsWith(root + path.sep)) {
    response.writeHead(403);
    response.end();
    return;
  }

  fs.readFile(file, (error, body) => {
    if (error) {
      response.writeHead(404);
      response.end();
      return;
    }
    const contentType = CONTENT_TYPES[path.extname(file)] ?? 'application/octet-stream';
    response.writeHead(200, { 'Content-Type': contentType });
    response.end(body);
  });
});

server.listen(ANY_FREE_PORT, HOST, () => {
  console.log(server.address().port);
});
