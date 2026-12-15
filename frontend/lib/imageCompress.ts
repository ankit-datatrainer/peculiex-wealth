const MAX_UPLOAD_BYTES = 15 * 1024 * 1024;
// Base64 adds a third to the file size. Leave room for the JSON and filename
// so the request stays below 900 KiB, which Finvoq's proxy accepts.
const MAX_PROXY_IMAGE_BYTES = 670 * 1024;
const ORIGINAL_TYPES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"]);

function readAsDataUrl(image: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result as string);
    reader.onerror = () => reject(new Error("Could not read the image file."));
    reader.readAsDataURL(image);
  });
}

function encodeImage(canvas: HTMLCanvasElement, type: string, quality: number): Promise<Blob> {
  return new Promise((resolve, reject) => {
    canvas.toBlob((blob) => {
      if (blob) resolve(blob);
      else reject(new Error("Could not compress the image."));
    }, type, quality);
  });
}

export async function compressImageForUpload(file: File): Promise<string> {
  if (!file.type.startsWith("image/") || file.type === "image/svg+xml" || !file.size) {
    throw new Error("Choose a non-empty image file such as PNG, JPG, GIF or WebP.");
  }
  if (file.size > MAX_UPLOAD_BYTES) {
    throw new Error("Images must be 15 MB or smaller.");
  }
  // Canvas would flatten a GIF into a still image. Large GIFs need the VPS
  // upload limit to accommodate the original bytes and base64 overhead.
  if (file.type === "image/gif" || (ORIGINAL_TYPES.has(file.type) && file.size <= MAX_PROXY_IMAGE_BYTES)) {
    return readAsDataUrl(file);
  }

  const url = URL.createObjectURL(file);
  try {
    const image = new Image();
    image.src = url;
    await image.decode().catch(() => {
      throw new Error("Could not open the image. Try exporting it as PNG, JPG or WebP.");
    });

    const canvas = document.createElement("canvas");
    const context = canvas.getContext("2d");
    if (!context) throw new Error("This browser could not prepare the image for upload.");

    const longestSide = Math.max(image.naturalWidth, image.naturalHeight);
    const type = file.type === "image/jpeg" ? "image/jpeg" : "image/webp";
    for (let side = Math.min(longestSide, 1920); side >= 1; side = Math.floor(side * 0.8)) {
      const scale = side / longestSide;
      canvas.width = Math.max(1, Math.round(image.naturalWidth * scale));
      canvas.height = Math.max(1, Math.round(image.naturalHeight * scale));
      context.imageSmoothingQuality = "high";
      context.drawImage(image, 0, 0, canvas.width, canvas.height);
      const encoded = await encodeImage(canvas, type, 0.86);
      if (encoded.size <= MAX_PROXY_IMAGE_BYTES) return readAsDataUrl(encoded);
    }
    throw new Error("Could not reduce the image to the upload limit.");
  } finally {
    URL.revokeObjectURL(url);
  }
}
