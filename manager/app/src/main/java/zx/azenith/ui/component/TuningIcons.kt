/*
 * Copyright (C) 2026-2027 Zexshia
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package zx.azenith.ui.component

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathFillType
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.unit.dp

/** The stacked-cards frame of the Preferences icon, with a different centre glyph. */
private const val FRAME =
    "M4,6L2,6v14c0,1.1 0.9,2 2,2h14v-2L4,20L4,6z" +
    "M20,2L8,2c-1.1,0 -2,0.9 -2,2v12c0,1.1 0.9,2 2,2h12c1.1,0 2,-0.9 2,-2L22,4c0,-1.1 -0.9,-2 -2,-2z"

private const val WIFI =
    "M8.48,8.48A7.8,7.8 0 0 1 19.52,8.48L18.53,9.47A6.4,6.4 0 0 0 9.47,9.47z" +
    "M10.75,10.75A4.6,4.6 0 0 1 17.25,10.75L16.26,11.74A3.2,3.2 0 0 0 11.74,11.74z" +
    "M12.8,13.7a1.2,1.2 0 1 0 2.4,0a1.2,1.2 0 1 0 -2.4,0z"

private const val CHIP =
    "M11,7h6v6h-6z M12.75,8.75v2.5h2.5v-2.5z" +
    "M12,5h1.2v2h-1.2z M14.8,5h1.2v2h-1.2z M12,13h1.2v2h-1.2z M14.8,13h1.2v2h-1.2z" +
    "M9,8h2v1.2h-2z M9,10.8h2v1.2h-2z M17,8h2v1.2h-2z M17,10.8h2v1.2h-2z"

private fun framed(name: String, glyph: String): ImageVector =
    ImageVector.Builder(
        name = name,
        defaultWidth = 24.dp,
        defaultHeight = 24.dp,
        viewportWidth = 24f,
        viewportHeight = 24f
    ).addPath(
        pathData = addPathNodes(FRAME + glyph),
        pathFillType = PathFillType.EvenOdd,
        fill = SolidColor(Color.Black)
    ).build()

object TuningIcons {
    val Network: ImageVector by lazy { framed("NetworkPresets", WIFI) }
    val Memory: ImageVector by lazy { framed("MemoryTuning", CHIP) }
}
