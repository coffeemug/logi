// The icons of the window's pages, in the manner of System Settings: a white symbol
// on a small coloured tile.

import SwiftUI

/// A page's icon, going by the page's name: a gear for General, a mouse for a mouse.
struct PageIcon: View {
    let page: String

    private var general: Bool { page == PanelModel.generalPage }

    var body: some View {
        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
            .fill(LinearGradient(colors: general ? [Color(white: 0.62), Color(white: 0.50)]
                                                 : [Color(white: 0.34), Color(white: 0.20)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(
                Image(systemName: general ? "gearshape.fill" : "computermouse.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.white)
            )
            .frame(width: 22, height: 22)
    }
}
