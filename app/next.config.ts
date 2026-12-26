import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // For the container image: copies only the files the server needs. Off
  // elsewhere, because "next start" does not support it.
  output: process.env.BUILD_STANDALONE ? "standalone" : undefined,
  // The app has no optimized images, so turn off that public endpoint. It has
  // been the source of several Next.js security advisories.
  images: { unoptimized: true },
  poweredByHeader: false,
};

export default nextConfig;
