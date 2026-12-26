package com.adoktl.ios

internal object TileIcons {
    const val columns = 5

    // Match Android's loadIconAtlases. The two direction variants share a slice.
    private val icons = intArrayOf(
        14, 0, 2, 3, 5,
        5, 4, 4, 7, 8,
        9, 10, 11, 13, 12,
        1, 6, 15, 16, 17,
        18, 19, 20, 21, 22
    )

    fun pack(source: IntArray, cell: Int, outline: Boolean): IntArray {
        val side = columns * cell
        val grid = IntArray(side * side)
        for (slot in icons.indices) {
            val slice = if (outline) {
                when (slot + 1) {
                    1, in 22..25 -> continue
                    18 -> 0
                    19 -> 1
                    20 -> 2
                    21 -> 3
                    else -> icons[slot]
                }
            } else icons[slot]
            val start = slice * cell * cell
            if (start + cell * cell > source.size) continue
            val mirrored = slot == 5 || slot == 7
            for (y in 0 until cell) {
                // Vulkan's shared tile shader samples the bottom row first.
                val row = side - 1 - (slot / columns * cell + y)
                val dst = row * side + slot % columns * cell
                val src = start + y * cell
                if (mirrored) {
                    for (x in 0 until cell) grid[dst + cell - 1 - x] = source[src + x]
                } else {
                    source.copyInto(grid, dst, src, src + cell)
                }
            }
        }
        return grid
    }
}
