const grain = document.querySelector(".grain");
const tile = document.createElement("canvas");
tile.width = 256;
tile.height = 256;
const context = tile.getContext("2d");

if (context) {
  const image = context.createImageData(256, 256);
  let seed = 47;

  function random() {
    seed = (seed + 0x6d2b79f5) | 0;
    let value = seed;
    value = Math.imul(value ^ (value >>> 15), value | 1);
    value ^= value + Math.imul(value ^ (value >>> 7), value | 61);
    return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
  }

  for (let index = 0; index < image.data.length; index += 4) {
    const value = 128 + (random() - 0.5) * 220;
    image.data[index] = value;
    image.data[index + 1] = value;
    image.data[index + 2] = value;
    image.data[index + 3] = 255;
  }
  context.putImageData(image, 0, 0);
  grain.style.backgroundImage = `url("${tile.toDataURL()}")`;
} else {
  grain.hidden = true;
}
