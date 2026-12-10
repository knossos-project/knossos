/*
 *  This file is a part of KNOSSOS.
 *
 *  (C) Copyright 2007-2018
 *  Max-Planck-Gesellschaft zur Foerderung der Wissenschaften e.V.
 *
 *  KNOSSOS is free software: you can redistribute it and/or modify
 *  it under the terms of the GNU General Public License version 2 of
 *  the License as published by the Free Software Foundation.
 *
 *  This program is distributed in the hope that it will be useful,
 *  but WITHOUT ANY WARRANTY; without even the implied warranty of
 *  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 *  GNU General Public License for more details.
 *  You should have received a copy of the GNU General Public License
 *  along with this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 *
 *  For further information, visit https://knossos.app
 *  or contact knossosteam@gmail.com
 */

#include "viewportortho.h"

#include "dataset.h"
#include "stateInfo.h"
#include "viewer.h"

ViewportOrtho::ViewportOrtho(QWidget *parent, ViewportType viewportType) : ViewportBase(parent, viewportType) {
    // v2 is negative because it goes from top to bottom on screen
    // n is positive if we want to look towards 0 and negative to look towards infinity
    switch(viewportType) {
    case VIEWPORT_XZ:
        v1 = {1, 0,  0};
        v2 = {0, 0, -1};
        n  = {0, 1,  0};
        break;
    case VIEWPORT_ZY:
        v1 = {0,  0, 1};
        v2 = {0, -1, 0};
        n  = {1,  0, 0};
        break;
    case VIEWPORT_XY:
    case VIEWPORT_ARBITRARY:
        v1 = {1,  0,  0};
        v2 = {0, -1,  0};
        n  = {0,  0, -1};
        break;
    default:
        throw std::runtime_error("ViewportOrtho::ViewportOrtho unknown vp");
    }

    zoomResetAction.setShortcut(QKeySequence("Ctrl+0"));
    zoomResetAction.setShortcutContext(Qt::WidgetShortcut);
    QObject::connect(&zoomResetAction, &QAction::triggered, state->viewer, &Viewer::zoomReset);
    menuButton.menu()->insertAction(zoomEndSeparator, &zoomResetAction);
    addAction(&zoomResetAction);
}

ViewportOrtho::~ViewportOrtho() {
    makeCurrent();
    for (auto & elem : textures) {
        elem.texHandle.destroy();
    }
}

void ViewportOrtho::initializeGL() {
    ViewportBase::initializeGL();
    resetTexture(Dataset::datasets.size());
}

void ViewportOrtho::paintGL() {
    glClearColor(0, 0, 0, 1);
    glClear(GL_DEPTH_BUFFER_BIT | GL_COLOR_BUFFER_BIT);
    glClearColor(0, 0, 0, 0);
    glEnable(GL_BLEND);
    glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
    if (state->gpuSlicer && state->viewer->gpuRendering) {
        renderViewportFast();
    } else {
        renderViewport();
    }
    renderViewportFrontFace();
}

void ViewportOrtho::mouseMoveEvent(QMouseEvent *event) {
    ViewportBase::mouseMoveEvent(event);
    Segmentation::singleton().brush.setView(static_cast<brush_t::view_t>(viewportType), v1, v2, n);
}

void ViewportOrtho::mousePressEvent(QMouseEvent *event) {
    Segmentation::singleton().brush.setView(static_cast<brush_t::view_t>(viewportType), v1, v2, n);
    ViewportBase::mousePressEvent(event);
}

void ViewportOrtho::resetTexture(const std::size_t layerCount) {
    resliceNecessary = decltype(resliceNecessary)(layerCount);
    resliceNecessaryCubes = decltype(resliceNecessaryCubes)(layerCount);
    for (auto && elem : resliceNecessary) {
        elem = true;// can’t use vector init ctor for atomics
    }
    const bool changedLayerCount{layerCount != textures.size()};
    const bool changedTextureSize{!textures.empty() && state->viewerState->texEdgeLength != textures[0].size};
    makeCurrent();
    if (changedLayerCount || changedTextureSize) {
        // a layer’s pixel buffer and GL texture are only created once it’s rendered (ensureTexture),
        // hidden layers would otherwise cost 2 × 4 × size² bytes per viewport each
        textures = decltype(textures)(layerCount);
        for (auto & tex : textures) {
            tex.size = state->viewerState->texEdgeLength;
        }
        if (state->gpuSlicer && viewportType == ViewportType::VIEWPORT_XY) {
            state->viewer->layers.clear();
            for (const auto & dset : Dataset::datasets) {
                if (!dset.isOverlay() && dset.bytesPerVoxel != 1) {
                    qWarning() << "GPU slicing doesn’t support 16 bit layers – layer" << state->viewer->layers.size() << "won’t be rendered";
                }
                state->viewer->layers.emplace_back(*context());
                state->viewer->layers.back().isOverlayData = dset.isOverlay();
                state->viewer->layers.back().createBogusCube(dset.cubeShape, dset.gpuCubeShape);
            }
            makeCurrent();// reset the surface
        }
    }
    for (auto & texture : textures) {
        texture.FOV = 1;
    }
}

void ViewportOrtho::ensureTexture(const std::size_t layerId) {
    auto & tex = textures[layerId];
    // the arb vp slices into its own buffers (Viewer::vpGenerateTexture, ViewportArb::updateOverlayTexture)
    if (viewportType != VIEWPORT_ARBITRARY && tex.texData.empty()) {
        // independent of the handle, Viewer::vpGenerateTexture writes into it unconditionally
        tex.texData.resize(4 * std::pow(tex.size, 2));
    }
    // also called while Viewport3D renders the slice planes, so check the current context instead of the own
    if (tex.texHandle.isCreated() || QOpenGLContext::currentContext() == nullptr) {
        return;
    }
    constexpr const QColor borderColor{0, 0, 255, 51};
    QImage image(tex.size, tex.size, QImage::Format_RGBA8888);
    image.fill(borderColor);
    tex.texHandle.setWrapMode(QOpenGLTexture::ClampToBorder);
    tex.texHandle.setBorderColor(borderColor);
    tex.texHandle.setData(image, QOpenGLTexture::DontGenerateMipMaps);// only level 0 is ever updated and sampled
    tex.texHandle.release();
    setTextureFilter(layerId, Dataset::datasets[layerId].renderSettings.textureFilter);
    resliceNecessary[layerId] = true;
}

void ViewportOrtho::releaseHiddenTextures() {
    for (std::size_t layerId{0}; layerId < textures.size() && layerId < Dataset::datasets.size(); ++layerId) {
        auto & tex = textures[layerId];
        if (Dataset::datasets[layerId].renderSettings.visible) {
            continue;
        }
        if (tex.texHandle.isCreated()) {
            tex.texHandle.destroy();// refuses without a valid current context
        }
        if (!tex.texHandle.isCreated()) {// keep the buffer as long as the texture could still be rendered into
            tex.texData = {};
        }
    }
}

void ViewportOrtho::applyTextureFilter() {
    for (std::size_t layerId{0}; layerId < textures.size(); ++layerId) {
        setTextureFilter(layerId, Dataset::datasets[layerId].renderSettings.textureFilter);
    }
}

void ViewportOrtho::setTextureFilter(std::size_t layerId, const QOpenGLTexture::Filter textureFilter) {
    auto & elem = textures[layerId].texHandle;
    if (elem.isCreated()) {
        elem.setMinMagFilters(textureFilter, textureFilter);
    }
}

void ViewportOrtho::sendCursorPosition() {
    if (hasCursor) {
        emit cursorPositionChanged(getCoordinateFromOrthogonalClick(mapFromGlobal(QCursor::pos()), *this), viewportType);
    }
}

void ViewportOrtho::zoom(const float step) {
    state->viewer->zoomRelative(step);
}

void ViewportOrtho::takeSnapshotDatasetSize(SnapshotOptions o) {
    o.size = width() / screenPxXPerDataPx / Dataset::current().scaleFactor.componentMul(v1).length();
    takeSnapshot(o);
}
