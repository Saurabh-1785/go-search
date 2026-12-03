import { defineConfig } from 'vite'

const proxy = {
  '/api/go': {target: 'http://127.0.0.1:8080', rewrite: (path: string) => path.replace(/^\/api\/go/, '')},
  '/api/ai': {target: 'http://127.0.0.1:8000', rewrite: (path: string) => path.replace(/^\/api\/ai/, '')},
}
export default defineConfig({server: {proxy}, preview: {proxy}})
